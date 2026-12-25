// Origin: wanda

package executor

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"sync"
)

const (
	// Version of the executor protocol (docs/EXECUTOR.md).
	Version = 1

	// MaxRequestFrame bounds one frame from the host: a write of maxWrite bytes as base64, and room
	// for the rest of its request.
	MaxRequestFrame = 8 << 20
)

var errFrameTooLarge = errors.New("a frame is longer than the protocol allows")

// readFrame gives the next frame: a 4-byte big-endian length and then that many bytes. It gives
// io.EOF only where the stream ends between frames.
func readFrame(r io.Reader) ([]byte, error) {
	var header [4]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return nil, err
	}
	length := binary.BigEndian.Uint32(header[:])
	if length > MaxRequestFrame {
		return nil, errFrameTooLarge
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(r, payload); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return nil, err
	}
	return payload, nil
}

// frameWriter writes whole frames from any goroutine. The first failure is kept, reported once and
// returned for every frame after it.
type frameWriter struct {
	mu      sync.Mutex
	w       io.Writer
	err     error
	onError func()
}

func (f *frameWriter) send(message any) error { return f.sendAfter(message, nil) }

// sendAfter is send, and calls first, if any, once the frame is the next to be written and before a
// byte of it is. It calls it too when the frame cannot be written.
func (f *frameWriter) sendAfter(message any, first func()) error {
	payload, err := json.Marshal(message)
	if err != nil {
		if first != nil {
			first()
		}
		return err
	}
	frame := make([]byte, 4, 4+len(payload))
	binary.BigEndian.PutUint32(frame, uint32(len(payload)))
	frame = append(frame, payload...)

	f.mu.Lock()
	defer f.mu.Unlock()
	if first != nil {
		first()
	}
	if f.err != nil {
		return f.err
	}
	if _, err := f.w.Write(frame); err != nil {
		f.err = err
		f.onError()
	}
	return f.err
}

// envelope reads who a request is from and what it asks for, without parsing the frame: the values
// of the other fields are stepped over, and the one parse of the frame, by the request's op, checks
// them. ok is false unless the frame is one object with nothing after it. exact is false when a
// field's name is not spelled as the protocol spells names, in lower case: the parse would take
// "Path" for "path".
func envelope(frame []byte) (head header, exact, ok bool) {
	at := skipSpace(frame, 0)
	if at >= len(frame) || frame[at] != '{' {
		return head, false, false
	}
	at = skipSpace(frame, at+1)
	exact = true
	var id, op []byte
	for more := at < len(frame) && frame[at] != '}'; more; {
		if at >= len(frame) || frame[at] != '"' {
			return head, false, false
		}
		end := stringEnd(frame, at)
		if end < 0 {
			return head, false, false
		}
		name := frame[at+1 : end-1]
		at = skipSpace(frame, end)
		if at >= len(frame) || frame[at] != ':' {
			return head, false, false
		}
		at = skipSpace(frame, at+1)
		end = valueEnd(frame, at)
		if end < 0 {
			return head, false, false
		}
		switch {
		case string(name) == "id":
			id = frame[at:end]
		case string(name) == "op":
			op = frame[at:end]
		}
		for _, letter := range name {
			if letter != '_' && (letter < 'a' || letter > 'z') && (letter < '0' || letter > '9') {
				exact = false
			}
		}
		at = skipSpace(frame, end)
		more = at < len(frame) && frame[at] == ','
		if more {
			at = skipSpace(frame, at+1)
		}
	}
	if at >= len(frame) || frame[at] != '}' || skipSpace(frame, at+1) != len(frame) {
		return head, false, false
	}
	if json.Unmarshal(id, &head.ID) != nil {
		return head, false, false
	}
	// An op that is not a string is no op, which the request is told.
	if json.Unmarshal(op, &head.Op) != nil {
		head.Op = ""
	}
	return head, exact, true
}

func skipSpace(b []byte, at int) int {
	for at < len(b) && (b[at] == ' ' || b[at] == '\t' || b[at] == '\n' || b[at] == '\r') {
		at++
	}
	return at
}

// stringEnd gives where the string that starts at b[at] ends, past its quote, or -1.
func stringEnd(b []byte, at int) int {
	for next := at + 1; ; next++ {
		quote := bytes.IndexByte(b[next:], '"')
		if quote < 0 {
			return -1
		}
		next += quote
		slashes := 0
		for b[next-1-slashes] == '\\' {
			slashes++
		}
		if slashes%2 == 0 {
			return next + 1
		}
	}
}

// valueEnd gives where the value that starts at b[at] ends, or -1.
func valueEnd(b []byte, at int) int {
	depth := 0
	for next := at; next < len(b); next++ {
		switch b[next] {
		case '"':
			end := stringEnd(b, next)
			if end < 0 || depth == 0 && next == at {
				return end
			}
			next = end - 1
		case '{', '[':
			depth++
		case '}', ']', ',', ' ', '\t', '\n', '\r':
			if depth == 0 {
				if next == at {
					return -1
				}
				return next
			}
			if b[next] == '}' || b[next] == ']' {
				if depth--; depth == 0 {
					return next + 1
				}
			}
		}
	}
	return -1
}
