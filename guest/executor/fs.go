// Origin: wanda

package executor

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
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
	// The most names of one directory that a list reads, to give the first of them in order. A
	// larger directory is reported truncated, and what is given of it is not in that order.
	maxNames = 1 << 18
	// The most that the sweep for staging files looks at, so that a server starts in good time.
	maxSwept = 200000
	sweepFor = 2 * time.Second
)

var (
	fileHash = regexp.MustCompile(`^[0-9a-f]{64}$`)
	// The name that stage gives a file.
	stagingName = regexp.MustCompile(`^\.wanda-[0-9a-f]{24}\.tmp$`)
)

// A variable so that a test can make it fail.
var syncDir = (*os.File).Sync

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
	case escapes(err):
		return fail("outside_tree", "the path leads outside the work tree")
	default:
		// The host is told little, so standard error keeps what happened.
		log.Printf("internal error: %v", err)
		return fail("internal", reason(err))
	}
}

// escapes says whether os.Root refused a path for leaving the tree. It does not export that error, so
// a test pins its text. Only the cause is looked at: the whole message holds the caller's path.
func escapes(err error) bool {
	var pathError *fs.PathError
	var linkError *os.LinkError
	switch {
	case errors.As(err, &pathError):
		err = pathError.Err
	case errors.As(err, &linkError):
		err = linkError.Err
	}
	return strings.Contains(err.Error(), "path escapes")
}

// stopped answers a file request that was killed before it was done.
func stopped() *opError { return fail("killed", "the request was killed") }

// openRegular gives a regular file. It does not wait on a pipe that has no writer.
func openRegular(root *os.Root, path string) (*os.File, fs.FileInfo, *opError) {
	file, err := root.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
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
	// Set for a read by lines.
	*window
}

// window is what a read by lines says of the lines that it gives. The first line is 1.
type window struct {
	From  int64 `json:"from_line"`
	Lines int64 `json:"lines"`
	Total int64 `json:"total_lines"`
	// The one line given is too long for the limit, and only its start is here.
	Cut bool `json:"cut"`
}

func (s *Server) read(ctx context.Context, frame []byte) (any, *opError) {
	var request struct {
		header
		Path     string `json:"path"`
		Offset   int64  `json:"offset"`
		Limit    int64  `json:"limit"`
		FromLine int64  `json:"from_line"`
		MaxLines int64  `json:"max_lines"`
	}
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not a read request")
	}
	if request.Offset < 0 || request.Offset > maxFile || request.Limit < 0 || request.Limit > maxRead {
		return nil, fail("bad_request", "offset or limit is out of range")
	}
	// From a byte or by lines, not both.
	if request.FromLine < 0 || request.MaxLines < 0 || (request.FromLine > 0 && request.Offset > 0) ||
		(request.FromLine == 0 && request.MaxLines > 0) {
		return nil, fail("bad_request", "from_line or max_lines is out of range")
	}
	limit := request.Limit
	if limit == 0 {
		limit = defaultRead
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	file, _, failure := openRegular(s.root, path)
	if failure != nil {
		return nil, failure
	}
	defer file.Close()

	if request.FromLine > 0 {
		return readLines(ctx, file, request.FromLine, request.MaxLines, int(limit))
	}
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

// readLines gives whole lines of a file from the line first, up to most of them (0 for no limit of
// their number) and limit bytes. A line ends after its "\n"; the last one may have none.
func readLines(ctx context.Context, file io.Reader, first, most int64, limit int) (any, *opError) {
	data := []byte{}
	var line, total int64 = 1, 0
	var offset, start int64 = 0, -1
	last := byte('\n')
	hash, size, failure := scan(ctx, file, func(_ int64, piece []byte) {
		last = piece[len(piece)-1]
		for len(piece) > 0 {
			end := bytes.IndexByte(piece, '\n') + 1
			part := piece
			if end > 0 {
				part = piece[:end]
			}
			if line >= first && (most == 0 || line-first < most) {
				if start < 0 {
					start = offset
				}
				// One byte more than the limit shows that there was more.
				data = append(data, part[:min(len(part), limit+1-len(data))]...)
			}
			offset += int64(len(part))
			piece = piece[len(part):]
			if end > 0 {
				line++
				total++
			}
		}
	})
	if failure != nil {
		return nil, failure
	}
	if size > 0 && last != '\n' {
		total++
	}
	cut := false
	if len(data) > limit {
		if end := bytes.LastIndexByte(data[:limit], '\n'); end >= 0 {
			data = data[:end+1]
		} else if data[limit] == '\n' && data[limit-1] != '\r' {
			// All of the line is here: only its "\n" did not fit.
			data = data[:limit]
		} else {
			data, cut = data[:limit], true
		}
	}
	lines := int64(bytes.Count(data, []byte{'\n'}))
	if len(data) > 0 && data[len(data)-1] != '\n' {
		lines++
	}
	eof := start < 0 || start+int64(len(data)) >= size
	view := &window{From: first, Lines: lines, Total: total, Cut: cut}
	return readResult{Data: data, Size: size, Hash: hash, EOF: eof, window: view}, nil
}

type writeResult struct {
	Hash string `json:"hash"`
	Size int    `json:"size"`
}

// parent opens the directory that is to hold a written file, and makes those on the way that are not
// there. It follows no link, which the root would: the host judges a write by the names in its path,
// and a link would hide `.git` behind another name. What is then done in the directory stays in it,
// whatever a command puts at those names meanwhile. The caller closes it.
func (s *Server) parent(directory string) (*os.Root, *opError) {
	current, err := s.root.OpenRoot(".")
	if err != nil {
		return nil, classify(err)
	}
	if directory == "." {
		return current, nil
	}
	for name := range strings.SplitSeq(directory, string(filepath.Separator)) {
		next, failure := enter(current, name)
		_ = current.Close()
		if failure != nil {
			return nil, failure
		}
		current = next
	}
	return current, nil
}

// enter opens the directory name in directory, which it makes if it has to.
func enter(directory *os.Root, name string) (*os.Root, *opError) {
	if err := directory.Mkdir(name, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
		return nil, classify(err)
	}
	named, err := directory.Lstat(name)
	switch {
	case err != nil:
		return nil, classify(err)
	case named.Mode()&fs.ModeSymlink != 0:
		return nil, fail("not_a_file", "the path goes through a link: write what it names")
	case !named.IsDir():
		return nil, fail("not_a_directory", "not a directory")
	}
	next, err := directory.OpenRoot(name)
	if err != nil {
		return nil, classify(err)
	}
	// A link that a command put there since would have been followed to another directory.
	opened, err := next.Stat(".")
	if err == nil && os.SameFile(named, opened) {
		return next, nil
	}
	_ = next.Close()
	if err != nil {
		return nil, classify(err)
	}
	return nil, fail("conflict", "the path has changed")
}

// write replaces a whole file in one step, only if it is what the caller expects: the file with the
// given hash, or no file at all. The new content is on disk before the check, so that little comes
// between the check and the replacement. A command that runs at that moment can still change the file
// between them.
//
// The new file takes the old one's mode, and its owner when the executor runs as root. Otherwise it
// is the executor's user's, without the set-id bits of another. Extended attributes are not kept, and
// other hard links to the old file keep the old content.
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
	// Cleaning drops a last "/" or "/.", which would make a file of what names a directory.
	last := request.Path[strings.LastIndexByte(request.Path, '/')+1:]
	if last == "" || last == "." || path == "." || path == ".." {
		return nil, fail("not_a_file", "it is a directory")
	}

	s.writes.Lock()
	defer s.writes.Unlock()

	// A request that is bound to fail makes nothing, not even a directory. The file is hashed once
	// only, after the new content is on disk.
	if _, failure := look(s.root, path, request.ExpectHash); failure != nil {
		return nil, failure
	}
	// After the look above, which answers `outside_tree` for a link that leaves the tree.
	directory, failure := s.parent(filepath.Dir(path))
	if failure != nil {
		return nil, failure
	}
	defer directory.Close()
	name := filepath.Base(path)
	staged, temporary, failure := stage(directory, data)
	if failure != nil {
		return nil, failure
	}
	// After a rename there is nothing left under this name, and the removal does nothing.
	defer func() { _ = directory.Remove(temporary) }()

	old, failure := expect(ctx, directory, name, request.ExpectHash)
	if failure != nil {
		_ = staged.Close()
		return nil, failure
	}
	if err := errors.Join(keep(staged, old), staged.Close()); err != nil {
		return nil, classify(err)
	}

	// The last moment at which a kill leaves the file as it was.
	if ctx.Err() != nil {
		return nil, stopped()
	}
	// A link fails where a rename would replace a file that a command made just now.
	var err error
	if request.ExpectHash == absent {
		err = directory.Link(temporary, name)
	} else {
		err = directory.Rename(temporary, name)
	}
	if err != nil {
		return nil, classify(err)
	}
	// The new name is on disk too before the write is answered, where the file system can do that.
	// The file is replaced by now, so a failure here must not tell the caller that it was not.
	if err := syncDirectory(directory); err != nil {
		log.Printf("a file was written, but its directory was not synced: %v", err)
	}
	sum := sha256.Sum256(data)
	return writeResult{Hash: hex.EncodeToString(sum[:]), Size: len(data)}, nil
}

// look checks what kind of thing is at path, without reading it. It gives the file that is to be
// replaced, or nil for one that is to be new.
func look(root *os.Root, path, hash string) (fs.FileInfo, *opError) {
	info, err := root.Lstat(path)
	switch {
	case errors.Is(err, fs.ErrNotExist) && hash == absent:
		return nil, nil
	case errors.Is(err, fs.ErrNotExist):
		return nil, fail("conflict", "the file is gone")
	case err != nil:
		return nil, classify(err)
	// A rename would put a file where the link is and leave what it names as it was.
	case info.Mode()&fs.ModeSymlink != 0:
		return nil, fail("not_a_file", "the path is a link: write what it names")
	case !info.Mode().IsRegular():
		return nil, fail("not_a_file", "not a regular file")
	case hash == absent:
		return nil, fail("conflict", "the file is already there")
	}
	return info, nil
}

// expect is look, and for a file that is to be replaced also checks that its content has the hash.
func expect(ctx context.Context, root *os.Root, path, hash string) (fs.FileInfo, *opError) {
	info, failure := look(root, path, hash)
	if failure != nil || info == nil {
		return nil, failure
	}
	file, _, failure := openRegular(root, path)
	if failure != nil {
		return nil, failure
	}
	defer file.Close()
	current, _, failure := scan(ctx, file, func(int64, []byte) {})
	if failure != nil {
		return nil, failure
	}
	if current != hash {
		return nil, fail("conflict", "the file has changed")
	}
	return info, nil
}

// keep gives staged the permissions of the file that it replaces, and its owner when running as root.
// old is nil for a new file. The set-id bits are never kept: the content is new, and a set-id program
// must not run what the model wrote. The mode is set whatever the process's mask takes from a new one.
func keep(staged *os.File, old fs.FileInfo) error {
	if old == nil {
		return staged.Chmod(0o644)
	}
	if os.Geteuid() == 0 {
		was := old.Sys().(*syscall.Stat_t)
		if err := staged.Chown(int(was.Uid), int(was.Gid)); err != nil {
			log.Printf("the owner of a file was not kept: %v", err)
		}
	}
	return staged.Chmod(old.Mode() & (fs.ModePerm | fs.ModeSticky))
}

// sweep removes the staging files that an executor which was killed in a write left in the tree. It
// is for the start of a server, before any write of its own.
func (s *Server) sweep() {
	// Bounded in time too: it runs before the host is greeted, which the host does not wait long for.
	left, deadline := maxSwept, time.Now().Add(sweepFor)
	// What cannot be read is left as it is, and no permission is changed to reach it.
	_ = fs.WalkDir(s.root.FS(), ".", func(name string, entry fs.DirEntry, err error) error {
		switch left--; {
		case left < 0 || time.Now().After(deadline):
			return fs.SkipAll
		case err != nil:
			log.Printf("staging files under %q are not swept: %v", name, err)
		case entry.IsDir() && entry.Name() == ".git":
			return fs.SkipDir
		case entry.Type().IsRegular() && stagingName.MatchString(entry.Name()):
			if err := s.root.Remove(name); err != nil {
				log.Printf("a staging file was not removed: %v", err)
			}
		}
		return nil
	})
}

// stage writes data to a new file of its own in directory, and gives it with its name there.
func stage(directory *os.Root, data []byte) (*os.File, string, *opError) {
	var random [12]byte
	if _, err := rand.Read(random[:]); err != nil {
		return nil, "", fail("internal", "no random bytes")
	}
	temporary := fmt.Sprintf(".wanda-%x.tmp", random)
	file, err := directory.OpenFile(temporary, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, "", classify(err)
	}
	_, err = file.Write(data)
	if err := errors.Join(err, file.Sync()); err != nil {
		_ = file.Close()
		_ = directory.Remove(temporary)
		return nil, "", classify(err)
	}
	return file, temporary, nil
}

func syncDirectory(root *os.Root) error {
	directory, err := root.OpenFile(".", os.O_RDONLY|syscall.O_DIRECTORY, 0)
	if err != nil { // the caller says so: the new name may not survive a crash
		return err
	}
	return errors.Join(syncDir(directory), directory.Close())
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

type statRequest struct {
	header
	Path string `json:"path"`
}

type listRequest struct {
	header
	Path  string `json:"path"`
	Limit int    `json:"limit"`
}

// stat describes what is at a path. A link is described itself, not what it names.
func (s *Server) stat(ctx context.Context, frame []byte) (any, *opError) {
	var request statRequest
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not a stat request")
	}
	path, failure := cleanPath(request.Path)
	if failure != nil {
		return nil, failure
	}
	if ctx.Err() != nil {
		return nil, stopped()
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
	// How many names are left out as not UTF-8: JSON would give the host another name.
	Skipped int `json:"skipped"`
}

// list gives the entries of a directory by name. With more than the limit, it gives the first of
// them and says so.
func (s *Server) list(ctx context.Context, frame []byte) (any, *opError) {
	var request listRequest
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

	names, err := directory.Readdirnames(maxNames + 1)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, classify(err)
	}
	result := listResult{Entries: []entry{}, Truncated: len(names) > maxNames}
	names = slices.DeleteFunc(names, func(name string) bool {
		if utf8.ValidString(name) {
			return false
		}
		result.Skipped++
		return true
	})
	slices.Sort(names)
	if len(names) > limit {
		names, result.Truncated = names[:limit], true
	}
	for _, name := range names {
		if ctx.Err() != nil {
			return nil, stopped()
		}
		// Looked up through the tree. One that went away meanwhile is left out.
		if info, err := s.root.Lstat(filepath.Join(path, name)); err == nil {
			result.Entries = append(result.Entries, describe(name, info))
		}
	}
	return result, nil
}
