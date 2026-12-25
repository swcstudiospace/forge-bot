// Origin: wanda

package executor

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"io/fs"
	"path"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	maxPattern     = 4096
	defaultMatches = 100
	maxMatches     = 1000
	// The longest line that is given back, and the most text of all the lines together.
	maxMatchLine = 2000
	maxMatchText = 256 << 10
	// What one search reads at most: the size of a file, the number of files and their bytes.
	maxSearchFile  = 8 << 20
	maxSearchFiles = 20000
	maxSearchBytes = 256 << 20
	// A file with a null byte this early is not text.
	sniffBytes = 8000
)

var errEnough = errors.New("enough")

// The most files and directories that one search passes, whether or not it reads them. A variable so
// that a test can lower it.
var maxSearchEntries = 200000

type match struct {
	Line int    `json:"line"`
	Text string `json:"text"`
	// Text is not all of the line, or not byte for byte.
	Cut bool `json:"cut"`
}

type fileMatches struct {
	Path    string  `json:"path"`
	Hash    string  `json:"hash"`
	Total   int     `json:"total_lines"`
	Matches []match `json:"matches"`
}

type searchResult struct {
	Files []fileMatches `json:"files"`
	// There may be more matches than these: a limit was reached.
	Truncated bool `json:"truncated"`
	// How many files were not looked at, as too large, not text, not to be read or of a name that is
	// not UTF-8.
	Skipped int `json:"skipped"`
}

type searcher struct {
	s       *Server
	ctx     context.Context
	pattern *regexp.Regexp
	glob    string
	start   string
	left    int
	text    int
	entries int
	files   int
	bytes   int64
	result  searchResult
}

// search looks for a regular expression (RE2, which takes linear time) in the lines of the text
// files under a path, in the order of their names. It does not follow links, or enter a ".git"
// directory below the path.
func (s *Server) search(ctx context.Context, frame []byte) (any, *opError) {
	var request struct {
		header
		Path       string `json:"path"`
		Pattern    string `json:"pattern"`
		Glob       string `json:"glob"`
		IgnoreCase bool   `json:"ignore_case"`
		MaxMatches int    `json:"max_matches"`
	}
	if err := decode(frame, &request); err != nil {
		return nil, fail("bad_request", "not a search request")
	}
	if request.Pattern == "" || len(request.Pattern) > maxPattern {
		return nil, fail("bad_request", "the pattern is empty or too long")
	}
	if request.MaxMatches < 0 || request.MaxMatches > maxMatches {
		return nil, fail("bad_request", "max_matches is out of range")
	}
	if len(request.Glob) > maxPath || !validGlob(request.Glob) {
		return nil, fail("bad_request", "the glob cannot be read")
	}
	expression := request.Pattern
	if request.IgnoreCase {
		expression = "(?i)" + expression
	}
	pattern, err := regexp.Compile(expression)
	if err != nil {
		return nil, fail("bad_request", "the pattern is not a regular expression: "+err.Error())
	}
	start := request.Path
	if start == "" {
		start = "."
	}
	start, failure := cleanPath(start)
	if failure != nil {
		return nil, failure
	}
	// What the tree would refuse, and io/fs does not take.
	if start == ".." || strings.HasPrefix(start, "../") {
		return nil, fail("outside_tree", "the path leads outside the work tree")
	}
	info, err := s.root.Stat(start)
	if err != nil {
		return nil, classify(err)
	}

	search := &searcher{s: s, ctx: ctx, pattern: pattern, glob: request.Glob, start: start, left: request.MaxMatches,
		text: maxMatchText, result: searchResult{Files: []fileMatches{}}}
	if search.left == 0 {
		search.left = defaultMatches
	}
	if !info.IsDir() {
		// The glob picks among files, one that is named included.
		if search.picks(start, path.Base(start)) {
			err = search.file(start)
		}
	} else {
		err = fs.WalkDir(s.root.FS(), start, search.visit)
	}
	switch {
	case ctx.Err() != nil:
		return nil, stopped()
	case err != nil && !errors.Is(err, errEnough):
		return nil, classify(err)
	}
	return search.result, nil
}

func (s *searcher) visit(name string, entry fs.DirEntry, err error) error {
	switch {
	case s.ctx.Err() != nil:
		return errEnough
	}
	if s.entries++; s.entries > maxSearchEntries {
		s.result.Truncated = true
		return errEnough
	}
	switch {
	// A directory that cannot be read is left out, and counted.
	case err != nil:
		s.result.Skipped++
		return nil
	case entry.IsDir():
		// One that is named is searched.
		if entry.Name() == ".git" && name != s.start {
			return fs.SkipDir
		}
		// JSON would give the host another name, and nothing below can be read by it.
		if !utf8.ValidString(entry.Name()) {
			s.result.Skipped++
			return fs.SkipDir
		}
		return nil
	case !entry.Type().IsRegular():
		return nil
	}
	if !s.picks(name, entry.Name()) {
		return nil
	}
	if !utf8.ValidString(entry.Name()) {
		s.result.Skipped++
		return nil
	}
	return s.file(name)
}

// picks says whether the glob takes the file at name. Without a slash it is matched against the
// file's own name, and with one against its path from where the search starts.
func (s *searcher) picks(name, base string) bool {
	if s.glob == "" {
		return true
	}
	if !strings.Contains(s.glob, "/") {
		return globMatches(s.glob, base)
	}
	if name == s.start {
		return globMatches(s.glob, base)
	}
	return globMatches(s.glob, strings.TrimPrefix(name, s.start+"/"))
}

// file searches one file. It gives errEnough when a limit is reached.
func (s *searcher) file(name string) error {
	if s.files++; s.files > maxSearchFiles || s.bytes >= maxSearchBytes {
		s.result.Truncated = true
		return errEnough
	}
	data, ok := s.read(name)
	if !ok {
		s.result.Skipped++
		return nil
	}

	found := fileMatches{Path: name, Matches: []match{}}
	// A byte order mark is not part of the first line.
	for rest := bytes.TrimPrefix(data, []byte("\xef\xbb\xbf")); len(rest) > 0; {
		line := rest
		if end := bytes.IndexByte(rest, '\n'); end >= 0 {
			// The "\r" of a "\r\n" is part of the line's end.
			line, rest = bytes.TrimSuffix(rest[:end], []byte{'\r'}), rest[end+1:]
		} else {
			rest = nil
		}
		found.Total++
		if found.Total%1024 == 0 && s.ctx.Err() != nil {
			return errEnough
		}
		if s.result.Truncated || !s.pattern.Match(line) {
			continue
		}
		text, cut := shorten(line)
		// A line that ends in a "\r" of its own is not shown byte for byte, as a read has it.
		cut = cut || bytes.HasSuffix(line, []byte{'\r'})
		if s.left == 0 || len(text) > s.text {
			// Counted on to the end of the file, for its number of lines.
			s.result.Truncated = true
			continue
		}
		s.left--
		s.text -= len(text)
		found.Matches = append(found.Matches, match{Line: found.Total, Text: text, Cut: cut})
	}
	if len(found.Matches) > 0 {
		sum := sha256.Sum256(data)
		found.Hash = hex.EncodeToString(sum[:])
		s.result.Files = append(s.result.Files, found)
	}
	if s.result.Truncated {
		return errEnough
	}
	return nil
}

// read gives the bytes of a text file that is not too large. All that it reads counts towards what
// one search reads, whether or not the file turns out to be text; one that does not is given up after
// its first bytes.
func (s *searcher) read(name string) ([]byte, bool) {
	file, info, failure := openRegular(s.s.root, name)
	if failure != nil {
		return nil, false
	}
	defer file.Close()
	if info.Size() > maxSearchFile {
		return nil, false
	}
	head := make([]byte, sniffBytes)
	n, err := io.ReadFull(file, head)
	s.bytes += int64(n)
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
		return nil, false
	}
	if bytes.IndexByte(head[:n], 0) >= 0 {
		return nil, false
	}
	rest, err := io.ReadAll(io.LimitReader(file, maxSearchFile+1-int64(n)))
	s.bytes += int64(len(rest))
	data := append(head[:n], rest...)
	if err != nil || len(data) > maxSearchFile {
		return nil, false
	}
	return data, true
}

// shorten gives a line as text of at most maxMatchLine bytes, and whether that is less than it.
func shorten(line []byte) (string, bool) {
	cut := len(line) > maxMatchLine
	if cut {
		end := maxMatchLine
		for end > 0 && !utf8.RuneStart(line[end]) {
			end--
		}
		line = line[:end]
	}
	return strings.ToValidUTF8(string(line), "\uFFFD"), cut || !utf8.Valid(line)
}

// validGlob says whether each part of a pattern between slashes can be read.
func validGlob(glob string) bool {
	for part := range strings.SplitSeq(glob, "/") {
		if _, err := path.Match(part, ""); err != nil {
			return false
		}
	}
	return true
}

// globMatches matches a name part by part, as path.Match does each, except that a part "**" takes
// any number of parts, none included. It follows every way through the pattern at once, so no
// pattern makes it slow.
func globMatches(glob, name string) bool {
	parts := strings.Split(glob, "/")
	// at[i] says that the parts before i can take the names seen so far.
	at := make([]bool, len(parts)+1)
	at[0] = true
	skip := func() {
		for index, part := range parts {
			if at[index] && part == "**" {
				at[index+1] = true
			}
		}
	}
	skip()
	for segment := range strings.SplitSeq(name, "/") {
		next := make([]bool, len(parts)+1)
		for index, part := range parts {
			if !at[index] {
				continue
			}
			if part == "**" {
				next[index] = true
			} else if matched, _ := path.Match(part, segment); matched {
				next[index+1] = true
			}
		}
		at = next
		skip()
	}
	return at[len(parts)]
}
