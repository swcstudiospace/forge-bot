// Origin: forge

package executor

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
)

const (
	maxPath     = 4096
	defaultRead = 256 << 10
	maxRead     = 1 << 20
	// The largest file that is read or replaced: every read hashes the whole of it.
	maxFile     = 64 << 20
	maxWrite    = 4 << 20
	defaultList = 1000
	maxList     = 10000
	absent      = "absent"
)

var fileHash = regexp.MustCompile(`^[0-9a-f]{64}$`)

// cleanPath takes a path relative to the work tree. It is cleaned by its text, so that "a/../b" is
// "b" for every request. A path that leads outside the tree, by its text or through a link, is
// refused by the tree when it is opened.
func cleanPath(path string) (string, *opError) {
	switch {
	case path == "" || len(path) > maxPath || strings.ContainsRune(path, 0):
		return "", fail("bad_request", "the path is empty, too long or holds a null byte")
	case filepath.IsAbs(path):
		return "", fail("outside_tree", "the path is not relative to the work tree")
	default:
		return filepath.Clean(path), nil
	}
}

func classify(err error) *opError {
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return fail("not_found", "no such file or directory")
	case errors.Is(err, fs.ErrExist):
		return fail("conflict", "the file is already there")
	case errors.Is(err, fs.ErrPermission):
		return fail("permission", "permission denied")
	case errors.Is(err, syscall.ENOTDIR):
		return fail("not_a_directory", "not a directory")
	case errors.Is(err, syscall.EISDIR):
		return fail("not_a_file", "it is a directory")
	// os.Root does not export its error for a path that leaves the tree; a test pins its text.
	case strings.Contains(err.Error(), "path escapes"):
		return fail("outside_tree", "the path leads outside the work tree")
	default:
		return fail("internal", reason(err))
	}
}

// stopped answers a file request that was killed before it was done.
func stopped() *opError { return fail("killed", "the request was killed") }

// open gives a regular file. It does not wait on a pipe that has no writer.
func (s *Server) open(path string) (*os.File, fs.FileInfo, *opError) {
	file, err := s.root.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, classify(err)
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, nil, classify(err)
	}
	if !info.Mode().IsRegular() {
		file.Close()
		return nil, nil, fail("not_a_file", "not a regular file")
	}
	return file, info, nil
}

// scan reads a whole file, gives its hash and size, and passes each piece to keep with the offset
// that the piece starts at.
func scan(ctx context.Context, file io.Reader, keep func(offset int64, piece []byte)) (string, int64, *opError) {
	hash := sha256.New()
	buffer := make([]byte, 64<<10)
	var size int64
	for {
		if ctx.Err() != nil {
			return "", 0, stopped()
		}
		n, err := file.Read(buffer)
		if n > 0 {
			hash.Write(buffer[:n])
			keep(size, buffer[:n])
			size += int64(n)
			if size > maxFile {
				return "", 0, fail("too_large", "the file is too large")
			}
		}
		if errors.Is(err, io.EOF) {
			return hex.EncodeToString(hash.Sum(nil)), size, nil
		}
		if err != nil {
			return "", 0, classify(err)
		}
	}
}

type readResult struct {
	Data []byte `json:"data_b64"`
	Size int64  `json:"size"`
	Hash string `json:"hash"`
	EOF  bool   `json:"eof"`
}

func (s *Server) read(ctx context.Context, frame []byte) (any, *opError) {
	var request struct {
		header
		Path   string `json:"path"`
		Offset int64  `json:"offset"`
		Limit  int64  `json:"limit"`
	}
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not a read request")
	}
	if request.Offset < 0 || request.Offset > maxFile || request.Limit < 0 || request.Limit > maxRead {
		return nil, fail("bad_request", "offset or limit is out of range")
	}
	limit := request.Limit
	if limit == 0 {
		limit = defaultRead
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	file, _, failure := s.open(path)
	if failure != nil {
		return nil, failure
	}
	defer file.Close()

	from, to := request.Offset, request.Offset+limit
	data := []byte{}
	hash, size, failure := scan(ctx, file, func(offset int64, piece []byte) {
		low := max(from-offset, 0)
		high := min(to-offset, int64(len(piece)))
		if low < high {
			data = append(data, piece[low:high]...)
		}
	})
	if failure != nil {
		return nil, failure
	}
	return readResult{Data: data, Size: size, Hash: hash, EOF: from+int64(len(data)) >= size}, nil
}

type writeResult struct {
	Hash string `json:"hash"`
	Size int    `json:"size"`
}

// write replaces a whole file in one step, only if it is what the caller expects: the file with the
// given hash, or no file at all. The new content is on disk before the check, so that little comes
// between the check and the replacement. A command that runs at that moment can still change the file
// between them.
func (s *Server) write(ctx context.Context, frame []byte) (any, *opError) {
	var request struct {
		header
		Path       string  `json:"path"`
		Data       *[]byte `json:"data_b64"`
		ExpectHash string  `json:"expect_hash"`
	}
	if err := decode(frame, &request); err != nil || request.Data == nil {
		return nil, fail("bad_request", "not a write request")
	}
	data := *request.Data
	if len(data) > maxWrite {
		return nil, fail("too_large", "the content is too large")
	}
	if request.ExpectHash != absent && !fileHash.MatchString(request.ExpectHash) {
		return nil, fail("bad_request", `expect_hash is a SHA-256 in lower-case hex, or "absent"`)
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	if path == "." || path == ".." {
		return nil, fail("not_a_file", "it is a directory")
	}

	s.writes.Lock()
	defer s.writes.Unlock()

	// A request that is bound to fail makes nothing, not even a directory.
	if _, failure := s.expect(ctx, path, request.ExpectHash); failure != nil {
		return nil, failure
	}
	staged, temporary, failure := s.stage(filepath.Dir(path), data)
	if failure != nil {
		return nil, failure
	}
	// After a rename there is nothing left under this name, and the removal does nothing.
	defer func() { _ = s.root.Remove(temporary) }()

	mode, failure := s.expect(ctx, path, request.ExpectHash)
	if failure != nil {
		_ = staged.Close()
		return nil, failure
	}
	// The mode that the file had, whatever the process's mask takes from a new one.
	if err := errors.Join(staged.Chmod(mode), staged.Close()); err != nil {
		return nil, classify(err)
	}

	// The last moment at which a kill leaves the file as it was.
	if ctx.Err() != nil {
		return nil, stopped()
	}
	// A link fails where a rename would replace a file that a command made just now.
	var err error
	if request.ExpectHash == absent {
		err = s.root.Link(temporary, path)
	} else {
		err = s.root.Rename(temporary, path)
	}
	if err != nil {
		return nil, classify(err)
	}
	sum := sha256.Sum256(data)
	return writeResult{Hash: hex.EncodeToString(sum[:]), Size: len(data)}, nil
}

// expect checks what is at path, and gives the mode that the new file takes.
func (s *Server) expect(ctx context.Context, path, hash string) (fs.FileMode, *opError) {
	info, err := s.root.Lstat(path)
	switch {
	case errors.Is(err, fs.ErrNotExist) && hash == absent:
		return 0o644, nil
	case errors.Is(err, fs.ErrNotExist):
		return 0, fail("conflict", "the file is gone")
	case err != nil:
		return 0, classify(err)
	// A rename would put a file where the link is and leave what it names as it was.
	case info.Mode()&fs.ModeSymlink != 0:
		return 0, fail("not_a_file", "the path is a link: write what it names")
	case !info.Mode().IsRegular():
		return 0, fail("not_a_file", "not a regular file")
	case hash == absent:
		return 0, fail("conflict", "the file is already there")
	}

	file, _, failure := s.open(path)
	if failure != nil {
		return 0, failure
	}
	defer file.Close()
	current, _, failure := scan(ctx, file, func(int64, []byte) {})
	if failure != nil {
		return 0, failure
	}
	if current != hash {
		return 0, fail("conflict", "the file has changed")
	}
	return info.Mode().Perm(), nil
}

// stage writes data to a new file of its own in directory, which it makes if it has to.
func (s *Server) stage(directory string, data []byte) (*os.File, string, *opError) {
	if directory != "." {
		if err := s.root.MkdirAll(directory, 0o755); err != nil {
			return nil, "", classify(err)
		}
	}
	var random [12]byte
	if _, err := rand.Read(random[:]); err != nil {
		return nil, "", fail("internal", "no random bytes")
	}
	temporary := filepath.Join(directory, fmt.Sprintf(".forge-%x.tmp", random))
	file, err := s.root.OpenFile(temporary, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, "", classify(err)
	}
	if _, err := file.Write(data); err != nil {
		_ = file.Close()
		_ = s.root.Remove(temporary)
		return nil, "", classify(err)
	}
	return file, temporary, nil
}

type entry struct {
	Name string `json:"name,omitempty"`
	Kind string `json:"kind"`
	Size int64  `json:"size"`
	Mode string `json:"mode"`
}

func describe(name string, info fs.FileInfo) entry {
	kind := "other"
	switch mode := info.Mode(); {
	case mode.IsRegular():
		kind = "file"
	case mode.IsDir():
		kind = "directory"
	case mode&fs.ModeSymlink != 0:
		kind = "link"
	}
	return entry{Name: name, Kind: kind, Size: info.Size(), Mode: fmt.Sprintf("%04o", info.Mode().Perm())}
}

type pathRequest struct {
	header
	Path  string `json:"path"`
	Limit int    `json:"limit"`
}

// stat describes what is at a path. A link is described itself, not what it names.
func (s *Server) stat(frame []byte) (any, *opError) {
	var request pathRequest
	if err := decode(frame, &request); err != nil || request.Limit != 0 {
		return nil, fail("bad_request", "not a stat request")
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	info, err := s.root.Lstat(path)
	if err != nil {
		return nil, classify(err)
	}
	return describe("", info), nil
}

type listResult struct {
	Entries   []entry `json:"entries"`
	Truncated bool    `json:"truncated"`
}

// list gives the entries of a directory by name. With more than the limit, it gives some of them
// and says so.
func (s *Server) list(frame []byte) (any, *opError) {
	var request pathRequest
	if err := decode(frame, &request); err != nil || request.Limit < 0 || request.Limit > maxList {
		return nil, fail("bad_request", "not a list request")
	}
	limit := request.Limit
	if limit == 0 {
		limit = defaultList
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	directory, err := s.root.OpenFile(path, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, classify(err)
	}
	defer directory.Close()

	names, err := directory.Readdirnames(limit + 1)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, classify(err)
	}
	result := listResult{Entries: []entry{}, Truncated: len(names) > limit}
	names = names[:min(len(names), limit)]
	slices.Sort(names)
	for _, name := range names {
		// Looked up through the tree. One that went away meanwhile is left out.
		if info, err := s.root.Lstat(filepath.Join(path, name)); err == nil {
			result.Entries = append(result.Entries, describe(name, info))
		}
	}
	return result, nil
}
