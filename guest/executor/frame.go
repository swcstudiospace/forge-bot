// Origin: forge

package executor

import (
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

func (f *frameWriter) send(message any) error {
	payload, err := json.Marshal(message)
	if err != nil {
		return err
	}
	frame := make([]byte, 4, 4+len(payload))
	binary.BigEndian.PutUint32(frame, uint32(len(payload)))
	frame = append(frame, payload...)

	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	if _, err := f.w.Write(frame); err != nil {
		f.err = err
		f.onError()
	}
	return f.err
}
