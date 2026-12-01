package main

import (
	"bytes"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestReadImageValidatesAndReadsSize(t *testing.T) {
	img := image.NewRGBA(image.Rect(0, 0, 3, 2))
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, img); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "clip.png")
	if err := os.WriteFile(path, encoded.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	data, mime, width, height, err := readImage(path)
	if err != nil {
		t.Fatal(err)
	}
	if mime != "image/png" || width != 3 || height != 2 || len(data) != encoded.Len() {
		t.Fatalf("got %s %dx%d, %d bytes", mime, width, height, len(data))
	}

	text := filepath.Join(t.TempDir(), "notes.txt")
	if err := os.WriteFile(text, []byte("not a picture"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, _, _, err := readImage(text); err == nil || !strings.Contains(err.Error(), "unsupported image") {
		t.Fatalf("text file: %v", err)
	}
}
