package gobackend

import (
	"bytes"
	"context"
	"crypto/cipher"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/dop251/goja"
	"golang.org/x/crypto/blowfish"
)

func newFileTestRuntime(t *testing.T) (*extensionRuntime, *goja.Runtime, *loadedExtension) {
	t.Helper()

	ext := &loadedExtension{
		ID: "segments-test-ext",
		Manifest: &ExtensionManifest{
			Name: "segments-test-ext",
			Permissions: ExtensionPermissions{
				File: true,
			},
		},
		DataDir: t.TempDir(),
	}
	runtime := newExtensionRuntime(ext)
	vm := goja.New()
	runtime.RegisterAPIs(vm)
	return runtime, vm, ext
}

func encryptBlowfishCBCSegments(t *testing.T, plaintext []byte, segmentSize int, keyHex, ivHex string, selected func(index int) bool) []byte {
	t.Helper()

	key, err := hex.DecodeString(keyHex)
	if err != nil {
		t.Fatalf("decode key: %v", err)
	}
	iv, err := hex.DecodeString(ivHex)
	if err != nil {
		t.Fatalf("decode iv: %v", err)
	}
	block, err := blowfish.NewCipher(key)
	if err != nil {
		t.Fatalf("blowfish: %v", err)
	}

	output := append([]byte(nil), plaintext...)
	for offset, index := 0, 0; offset < len(output); offset, index = offset+segmentSize, index+1 {
		if !selected(index) {
			continue
		}
		end := offset + segmentSize
		if end > len(output) {
			end = len(output)
		}
		cipher.NewCBCEncrypter(block, iv).CryptBlocks(output[offset:end], output[offset:end])
	}
	return output
}

func TestExtensionRuntime_TransformPatternedBlocksDecryptsSelectedSegments(t *testing.T) {
	_, vm, ext := newFileTestRuntime(t)

	const segmentSize = 32
	const keyHex = "0123456789ABCDEFF0E1D2C3B4A59687"
	const ivHex = "0001020304050607"

	plaintext := make([]byte, segmentSize*6)
	for i := range plaintext {
		plaintext[i] = byte(i*7 + 3)
	}
	encrypted := encryptBlowfishCBCSegments(t, plaintext, segmentSize, keyHex, ivHex, func(index int) bool {
		return index%3 == 0
	})

	inputPath := filepath.Join(ext.DataDir, "encrypted.bin")
	if err := os.WriteFile(inputPath, encrypted, 0644); err != nil {
		t.Fatalf("write input: %v", err)
	}

	result, err := vm.RunString(`
		(function() {
			var res = file.transformPatternedBlocks("encrypted.bin", "decrypted.bin", {
				operation: "decrypt",
				algorithm: "blowfish",
				mode: "cbc",
				key: "` + keyHex + `",
				keyEncoding: "hex",
				iv: "` + ivHex + `",
				ivEncoding: "hex",
				padding: "none",
				segmentSize: ` + "32" + `,
				transformEvery: 3,
				transformOffset: 0,
				bufferSize: 1048576,
				transformPartial: false
			});
			return JSON.stringify(res);
		})()
	`)
	if err != nil {
		t.Fatalf("transform eval failed: %v", err)
	}

	var decoded struct {
		Success             bool   `json:"success"`
		Error               string `json:"error"`
		Path                string `json:"path"`
		BytesProcessed      int64  `json:"bytes_processed"`
		SegmentsProcessed   int64  `json:"segments_processed"`
		SegmentsTransformed int64  `json:"segments_transformed"`
	}
	decodeJSONInto(t, result, &decoded)
	if !decoded.Success {
		t.Fatalf("transform failed: %s", decoded.Error)
	}
	if decoded.SegmentsProcessed != 6 || decoded.SegmentsTransformed != 2 {
		t.Fatalf("segments processed=%d transformed=%d, want 6/2", decoded.SegmentsProcessed, decoded.SegmentsTransformed)
	}

	got, err := os.ReadFile(filepath.Join(ext.DataDir, "decrypted.bin"))
	if err != nil {
		t.Fatalf("read output: %v", err)
	}
	if !bytes.Equal(got, plaintext) {
		t.Fatalf("decrypted output mismatch\n got=%x\nwant=%x", got, plaintext)
	}
}

func TestExtensionRuntime_TransformPatternedBlocksSkipsPartialTailByDefault(t *testing.T) {
	_, vm, ext := newFileTestRuntime(t)

	inputPath := filepath.Join(ext.DataDir, "encrypted.bin")
	if err := os.WriteFile(inputPath, make([]byte, 30), 0644); err != nil {
		t.Fatalf("write input: %v", err)
	}

	result, err := vm.RunString(`
		(function() {
			var res = file.transformPatternedBlocks("encrypted.bin", "out.bin", {
				operation: "decrypt",
				algorithm: "blowfish",
				mode: "cbc",
				key: "0123456789ABCDEFF0E1D2C3B4A59687",
				keyEncoding: "hex",
				iv: "0001020304050607",
				ivEncoding: "hex",
				padding: "none",
				segmentSize: 32,
				transformEvery: 1
			});
			return JSON.stringify(res);
		})()
	`)
	if err != nil {
		t.Fatalf("transform eval failed: %v", err)
	}

	var decoded struct {
		Success             bool   `json:"success"`
		Error               string `json:"error"`
		SegmentsTransformed int64  `json:"segments_transformed"`
	}
	decodeJSONInto(t, result, &decoded)
	if !decoded.Success {
		t.Fatalf("transform failed: %s", decoded.Error)
	}
	if decoded.SegmentsTransformed != 0 {
		t.Fatalf("segments transformed = %d, want 0 for a partial tail", decoded.SegmentsTransformed)
	}
}

func TestExtensionRuntime_TransformPatternedBlocksRejectsMisalignedPartial(t *testing.T) {
	_, vm, ext := newFileTestRuntime(t)

	inputPath := filepath.Join(ext.DataDir, "encrypted.bin")
	if err := os.WriteFile(inputPath, make([]byte, 30), 0644); err != nil {
		t.Fatalf("write input: %v", err)
	}

	result, err := vm.RunString(`
		(function() {
			var res = file.transformPatternedBlocks("encrypted.bin", "out.bin", {
				operation: "decrypt",
				algorithm: "blowfish",
				mode: "cbc",
				key: "0123456789ABCDEFF0E1D2C3B4A59687",
				keyEncoding: "hex",
				iv: "0001020304050607",
				ivEncoding: "hex",
				padding: "none",
				segmentSize: 32,
				transformEvery: 1,
				transformPartial: true
			});
			return JSON.stringify(res);
		})()
	`)
	if err != nil {
		t.Fatalf("transform eval failed: %v", err)
	}

	var decoded struct {
		Success bool   `json:"success"`
		Error   string `json:"error"`
	}
	decodeJSONInto(t, result, &decoded)
	if decoded.Success {
		t.Fatal("expected a misaligned partial segment to fail")
	}
	if decoded.Error == "" {
		t.Fatal("expected an error message")
	}
}

func decodeJSONInto(t *testing.T, value goja.Value, target any) {
	t.Helper()
	if err := json.Unmarshal([]byte(value.String()), target); err != nil {
		t.Fatalf("decode result: %v", err)
	}
}

func TestDownloadSegmentToFileResumesPartialPart(t *testing.T) {
	payload := bytes.Repeat([]byte("segment-data-"), 16)
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		rangeHeader := r.Header.Get("Range")
		if rangeHeader == "" {
			w.Header().Set("Content-Length", strconv.Itoa(len(payload)))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
			return
		}
		start := 0
		if _, err := fmt.Sscanf(rangeHeader, "bytes=%d-", &start); err != nil {
			t.Errorf("bad range: %v", err)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Range", "bytes "+strconv.Itoa(start)+"-"+strconv.Itoa(len(payload)-1)+"/"+strconv.Itoa(len(payload)))
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write(payload[start:])
	}))
	defer server.Close()

	dir := t.TempDir()
	partPath := filepath.Join(dir, "part.bin")
	prefix := payload[:8]
	if err := os.WriteFile(partPath, prefix, 0644); err != nil {
		t.Fatalf("seed part: %v", err)
	}

	_, vm, _ := newFileTestRuntime(t)
	runtime := newExtensionRuntime(&loadedExtension{ID: "seg", Manifest: &ExtensionManifest{Name: "seg"}})
	runtime.vm = vm

	progress := make(chan int64, 16)
	size, err := runtime.downloadSegmentToFile(
		context.Background(),
		server.Client(),
		segmentSpec{URL: server.URL},
		partPath,
		nil,
		"test-agent",
		progress,
	)
	if err != nil {
		t.Fatalf("download segment: %v", err)
	}
	if size != int64(len(payload)) {
		t.Fatalf("size = %d, want %d", size, len(payload))
	}
	got, err := os.ReadFile(partPath)
	if err != nil {
		t.Fatalf("read part: %v", err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("resumed part mismatch")
	}
	if requests == 0 {
		t.Fatal("expected at least one request")
	}
}

func TestSegmentListHashIncludesHeaders(t *testing.T) {
	first := []segmentSpec{{URL: "https://example.com/a", Headers: map[string]string{"Range": "bytes=0-9"}}}
	second := []segmentSpec{{URL: "https://example.com/a", Headers: map[string]string{"Range": "bytes=10-19"}}}
	if segmentListHash(first) == segmentListHash(second) {
		t.Fatal("segment hash must distinguish byte-range headers")
	}
}
