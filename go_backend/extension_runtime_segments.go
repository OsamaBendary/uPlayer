package gobackend

import (
	"context"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/dop251/goja"
)

// segmentSpec is one entry of file.downloadSegments(segments, ...). Extensions
// may pass plain URL strings or {url, headers} objects.
type segmentSpec struct {
	URL     string
	Headers map[string]string
}

// segmentCheckpoint is the on-disk resume state for a segmented download. The
// hash binds the checkpoint to one exact segment list so a changed manifest
// cannot be concatenated with stale parts.
type segmentCheckpoint struct {
	Hash      string           `json:"hash"`
	Segments  []segmentRecord  `json:"segments"`
	UpdatedAt int64            `json:"updated_at"`
}

type segmentRecord struct {
	Index int   `json:"index"`
	Size  int64 `json:"size"`
}

func segmentListHash(segments []segmentSpec) string {
	hash := sha256.New()
	for _, segment := range segments {
		hash.Write([]byte(segment.URL))
		hash.Write([]byte{0})
		// Per-segment headers matter for HLS byte-range segments: the same URL
		// can appear several times with different Range values.
		for name, value := range segment.Headers {
			hash.Write([]byte(name))
			hash.Write([]byte{':'})
			hash.Write([]byte(value))
			hash.Write([]byte{0})
		}
		hash.Write([]byte{0xff})
	}
	return hex.EncodeToString(hash.Sum(nil))
}

func (r *extensionRuntime) fileDownloadSegments(call goja.FunctionCall) goja.Value {
	if len(call.Arguments) < 2 {
		return r.jsError("segments and output path are required")
	}

	segments, err := parseSegmentSpecs(call.Arguments[0].Export())
	if err != nil {
		return r.jsError("%s", err.Error())
	}
	if len(segments) == 0 {
		return r.jsError("segments must be a non-empty array")
	}

	fullPath, err := r.validatePath(call.Arguments[1].String())
	if err != nil {
		return r.jsError("%s", err.Error())
	}

	options := parseRuntimeOptionsArgument(call, 2)
	commonHeaders := runtimeStringMapOption(options, "headers")
	ua := appUserAgent()
	if value := commonHeaders["User-Agent"]; value != "" {
		ua = value
	}
	maxParallel := int(runtimeOptionInt64(options, "maxParallel", 4))
	if maxParallel < 1 {
		maxParallel = 1
	}
	if maxParallel > 8 {
		maxParallel = 8
	}
	persistentCheckpoint := runtimeOptionBool(options, "persistentCheckpoint", false)
	var onProgress goja.Callable
	if progressValue, ok := options["onProgress"]; ok {
		if callable, ok := goja.AssertFunction(r.vm.ToValue(progressValue)); ok {
			onProgress = callable
		}
	}

	for index, segment := range segments {
		if strings.TrimSpace(segment.URL) == "" {
			return r.jsError("segment %d is missing a URL", index)
		}
		if err := r.validateDomain(segment.URL); err != nil {
			return r.jsError("segment %d: %s", index, err.Error())
		}
	}

	dir := filepath.Dir(fullPath)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return r.jsError("failed to create output directory: %v", err)
	}

	unlock := lockDownloadOutputPath(fullPath)
	defer unlock()

	partsDir := fullPath + ".segments"
	checkpointPath := fullPath + ".segments.json"
	hash := segmentListHash(segments)

	completed := map[int]int64{}
	if persistentCheckpoint {
		completed = loadSegmentCheckpoint(checkpointPath, hash, len(segments))
	} else {
		_ = os.Remove(checkpointPath)
	}

	if err := os.MkdirAll(partsDir, 0755); err != nil {
		return r.jsError("failed to create segment staging directory: %v", err)
	}

	client := r.downloadClient
	if client == nil {
		client = r.httpClient
	}

	itemID := r.getActiveDownloadItemID()
	baseCtx := context.Background()
	if itemID != "" {
		baseCtx = downloadCancelContext(itemID)
	} else if requestID := r.getActiveRequestID(); requestID != "" {
		baseCtx = extensionRequestCancelContext(requestID)
	}
	ctx, cancel := context.WithCancel(baseCtx)
	defer cancel()

	if itemID != "" {
		SetItemDownloading(itemID)
	}

	type segmentResult struct {
		index int
		size  int64
		err   error
	}
	progressCh := make(chan int64, 64)
	resultCh := make(chan segmentResult, len(segments))
	sem := make(chan struct{}, maxParallel)
	var wg sync.WaitGroup
	var checkpointMu sync.Mutex

	checkpoint := segmentCheckpoint{Hash: hash, Segments: make([]segmentRecord, 0, len(segments))}
	for index, size := range completed {
		checkpoint.Segments = append(checkpoint.Segments, segmentRecord{Index: index, Size: size})
	}

	for index, segment := range segments {
		if size, ok := completed[index]; ok {
			partPath := filepath.Join(partsDir, fmt.Sprintf("%06d.part", index))
			if stat, statErr := os.Stat(partPath); statErr == nil && stat.Size() == size {
				continue
			}
			delete(completed, index)
		}

		wg.Add(1)
		go func(index int, segment segmentSpec) {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
			case <-ctx.Done():
				resultCh <- segmentResult{index: index, err: ctx.Err()}
				return
			}
			defer func() { <-sem }()

			partPath := filepath.Join(partsDir, fmt.Sprintf("%06d.part", index))
			size, err := r.downloadSegmentToFile(ctx, client, segment, partPath, commonHeaders, ua, progressCh)
			if err != nil {
				resultCh <- segmentResult{index: index, err: err}
				return
			}
			checkpointMu.Lock()
			checkpoint.Segments = append(checkpoint.Segments, segmentRecord{Index: index, Size: size})
			if persistentCheckpoint {
				saveSegmentCheckpoint(checkpointPath, checkpoint)
			}
			checkpointMu.Unlock()
			resultCh <- segmentResult{index: index, size: size}
		}(index, segment)
	}

	go func() {
		wg.Wait()
		close(resultCh)
	}()

	pending := len(segments) - len(completed)
	var written int64
	var completedCount = len(completed)
	lastNotify := time.Time{}

	notify := func(force bool) {
		if onProgress == nil {
			return
		}
		if !force && time.Since(lastNotify) < 150*time.Millisecond {
			return
		}
		lastNotify = time.Now()
		_, _ = onProgress(
			goja.Undefined(),
			r.vm.ToValue(written),
			r.vm.ToValue(int64(0)),
			r.vm.ToValue(completedCount),
			r.vm.ToValue(len(segments)),
		)
	}
	notify(true)

	for pending > 0 {
		select {
		case delta := <-progressCh:
			written += delta
			notify(false)
		case result, ok := <-resultCh:
			if !ok {
				pending = 0
				break
			}
			if result.err != nil {
				cancel()
				return r.jsError("segment %d failed: %v", result.index, result.err)
			}
			pending--
			completedCount++
			notify(true)
		case <-ctx.Done():
			return r.jsError("download cancelled")
		}
	}

	// Drain any progress events emitted before the workers finished.
	for {
		select {
		case delta := <-progressCh:
			written += delta
		default:
			goto concat
		}
	}

concat:
	stagedPath := stagedDownloadPath(fullPath)
	_ = os.Remove(stagedPath)
	output, err := os.Create(stagedPath)
	if err != nil {
		return r.jsError("failed to create output file: %v", err)
	}
	promoted := false
	defer func() {
		_ = output.Close()
		if !promoted {
			_ = os.Remove(stagedPath)
		}
	}()

	var totalBytes int64
	for index := range segments {
		partPath := filepath.Join(partsDir, fmt.Sprintf("%06d.part", index))
		part, err := os.Open(partPath)
		if err != nil {
			return r.jsError("failed to open segment %d: %v", index, err)
		}
		written, err := io.Copy(output, part)
		_ = part.Close()
		if err != nil {
			return r.jsError("failed to append segment %d: %v", index, err)
		}
		totalBytes += written
	}

	if err := output.Sync(); err != nil {
		return r.jsError("failed to sync output file: %v", err)
	}
	if err := output.Close(); err != nil {
		return r.jsError("failed to finalize output file: %v", err)
	}
	if err := os.Rename(stagedPath, fullPath); err != nil {
		return r.jsError("failed to publish output file: %v", err)
	}
	promoted = true
	syncDir(dir)

	_ = os.RemoveAll(partsDir)
	_ = os.Remove(checkpointPath)

	notify(true)
	GoLog("[Extension:%s] Segmented download complete: %d segments, %d bytes -> %s\n", r.extensionID, len(segments), totalBytes, fullPath)

	return r.jsSuccess(map[string]any{
		"path":               fullPath,
		"size":               totalBytes,
		"bytes_written":      totalBytes,
		"segments":           len(segments),
		"segments_downloaded": completedCount,
	})
}

func parseSegmentSpecs(value any) ([]segmentSpec, error) {
	raw, ok := value.([]any)
	if !ok {
		return nil, fmt.Errorf("segments must be an array")
	}
	segments := make([]segmentSpec, 0, len(raw))
	for index, item := range raw {
		switch typed := item.(type) {
		case string:
			segments = append(segments, segmentSpec{URL: strings.TrimSpace(typed)})
		case map[string]any:
			url, _ := typed["url"].(string)
			segments = append(segments, segmentSpec{
				URL:     strings.TrimSpace(url),
				Headers: runtimeStringMapOption(typed, "headers"),
			})
		default:
			return nil, fmt.Errorf("segment %d must be a URL string or object", index)
		}
	}
	return segments, nil
}

func runtimeStringMapOption(options map[string]any, key string) map[string]string {
	if options == nil {
		return nil
	}
	raw, ok := options[key]
	if !ok || raw == nil {
		return nil
	}
	source, ok := raw.(map[string]any)
	if !ok {
		return nil
	}
	result := make(map[string]string, len(source))
	for name, value := range source {
		result[name] = fmt.Sprintf("%v", value)
	}
	return result
}

func loadSegmentCheckpoint(path, hash string, count int) map[int]int64 {
	completed := map[int]int64{}
	data, err := os.ReadFile(path)
	if err != nil {
		return completed
	}
	var checkpoint segmentCheckpoint
	if err := json.Unmarshal(data, &checkpoint); err != nil {
		return completed
	}
	if checkpoint.Hash != hash {
		return completed
	}
	for _, record := range checkpoint.Segments {
		if record.Index >= 0 && record.Index < count && record.Size > 0 {
			completed[record.Index] = record.Size
		}
	}
	return completed
}

func saveSegmentCheckpoint(path string, checkpoint segmentCheckpoint) {
	checkpoint.UpdatedAt = time.Now().Unix()
	data, err := json.Marshal(checkpoint)
	if err != nil {
		return
	}
	tempPath := path + ".tmp"
	if err := os.WriteFile(tempPath, data, 0644); err != nil {
		return
	}
	_ = os.Rename(tempPath, path)
}

func (r *extensionRuntime) downloadSegmentToFile(
	ctx context.Context,
	client *http.Client,
	segment segmentSpec,
	partPath string,
	commonHeaders map[string]string,
	ua string,
	progressCh chan<- int64,
) (int64, error) {
	const maxAttempts = 4
	var lastErr error
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		size, err := r.downloadSegmentAttempt(ctx, client, segment, partPath, commonHeaders, ua, progressCh)
		if err == nil {
			return size, nil
		}
		lastErr = err
		if attempt == maxAttempts || ctx.Err() != nil {
			break
		}
		select {
		case <-time.After(time.Duration(attempt) * 500 * time.Millisecond):
		case <-ctx.Done():
			return 0, ctx.Err()
		}
	}
	return 0, lastErr
}

func (r *extensionRuntime) downloadSegmentAttempt(
	ctx context.Context,
	client *http.Client,
	segment segmentSpec,
	partPath string,
	commonHeaders map[string]string,
	ua string,
	progressCh chan<- int64,
) (int64, error) {
	var offset int64
	// Byte-range HLS segments carry an explicit Range header that addresses a
	// slice of a shared URL, so offset-based resume would overwrite it with a
	// different range. Re-fetch those from scratch instead.
	hasExplicitRange := false
	for name := range segment.Headers {
		if strings.EqualFold(name, "Range") {
			hasExplicitRange = true
			break
		}
	}
	if !hasExplicitRange {
		if stat, err := os.Stat(partPath); err == nil && stat.Size() > 0 {
			offset = stat.Size()
		}
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, segment.URL, nil)
	if err != nil {
		return 0, err
	}
	for key, value := range commonHeaders {
		req.Header.Set(key, value)
	}
	for key, value := range segment.Headers {
		req.Header.Set(key, value)
	}
	if req.Header.Get("User-Agent") == "" {
		req.Header.Set("User-Agent", ua)
	}
	if offset > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}

	req, watchdog := bindStallWatchdog(req, downloadStallTimeout)
	defer watchdog.stop()

	resp, err := client.Do(req)
	if err != nil {
		if watchdog.stalled.Load() {
			return 0, fmt.Errorf("download stalled")
		}
		return 0, err
	}
	defer resp.Body.Close()

	if offset > 0 && resp.StatusCode == http.StatusRequestedRangeNotSatisfiable {
		_ = os.Remove(partPath)
		return 0, fmt.Errorf("server rejected resume at %d bytes", offset)
	}
	if offset > 0 && resp.StatusCode == http.StatusOK {
		// The server ignored Range; restart this segment from zero.
		offset = 0
	}
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return 0, fmt.Errorf("HTTP %d", resp.StatusCode)
	}

	flags := os.O_CREATE | os.O_WRONLY
	if offset > 0 {
		flags |= os.O_APPEND
	} else {
		flags |= os.O_TRUNC
	}
	file, err := os.OpenFile(partPath, flags, 0644)
	if err != nil {
		return 0, err
	}
	defer file.Close()

	buf := make([]byte, 32*1024)
	for {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		nr, readErr := resp.Body.Read(buf)
		if nr > 0 {
			watchdog.reset()
			nw, writeErr := file.Write(buf[:nr])
			offset += int64(nw)
			if writeErr != nil {
				return 0, writeErr
			}
			select {
			case progressCh <- int64(nw):
			default:
			}
		}
		if readErr != nil {
			if readErr == io.EOF {
				break
			}
			return 0, readErr
		}
	}

	if err := file.Sync(); err != nil {
		return 0, err
	}
	return offset, nil
}

// fileTransformPatternedBlocks implements file.transformPatternedBlocks(input,
// output, options, onProgress). It applies a block cipher to every Nth segment
// of a file while copying the rest unchanged, restarting the IV/counter for
// each selected segment. This is the Deezer download decryption contract.
func (r *extensionRuntime) fileTransformPatternedBlocks(call goja.FunctionCall) goja.Value {
	if len(call.Arguments) < 3 {
		return r.jsError("input path, output path and options are required")
	}

	inputPath, err := r.validatePath(call.Arguments[0].String())
	if err != nil {
		return r.jsError("%s", err.Error())
	}
	outputPath, err := r.validatePath(call.Arguments[1].String())
	if err != nil {
		return r.jsError("%s", err.Error())
	}
	if inputPath == outputPath {
		return r.jsError("input and output paths must differ")
	}

	options := parseRuntimeOptionsArgument(call, 2)
	parsedOptions, err := parseRuntimeBlockCipherOptions(options)
	if err != nil {
		return r.jsError("%s", err.Error())
	}
	if parsedOptions.Mode != "cbc" && parsedOptions.Mode != "ctr" {
		return r.jsError("unsupported block cipher mode: %s", parsedOptions.Mode)
	}
	if parsedOptions.Padding != "none" {
		return r.jsError("patterned file transforms only support padding: none")
	}

	operation := strings.ToLower(runtimeOptionString(options, "operation", "decrypt"))
	if operation != "decrypt" && operation != "encrypt" {
		return r.jsError("operation must be decrypt or encrypt")
	}
	segmentSize := runtimeOptionInt64(options, "segmentSize", 0)
	if segmentSize <= 0 {
		return r.jsError("segmentSize must be greater than zero")
	}
	every := runtimeOptionInt64(options, "transformEvery", 1)
	if every <= 0 {
		return r.jsError("transformEvery must be greater than zero")
	}
	transformOffset := runtimeOptionInt64(options, "transformOffset", 0)
	if transformOffset < 0 || transformOffset >= every {
		return r.jsError("transformOffset must be between 0 and transformEvery - 1")
	}
	bufferSize := runtimeOptionInt64(options, "bufferSize", 1<<20)
	transformPartial := runtimeOptionBool(options, "transformPartial", false)

	block, err := newRuntimeBlockCipher(parsedOptions)
	if err != nil {
		return r.jsError("%s", err.Error())
	}
	blockSize := block.BlockSize()
	if len(parsedOptions.IV) != blockSize {
		return r.jsError("iv must be %d bytes for %s", blockSize, parsedOptions.Algorithm)
	}
	if parsedOptions.Mode == "cbc" && segmentSize%int64(blockSize) != 0 {
		return r.jsError("segmentSize must be a multiple of %d bytes for CBC", blockSize)
	}
	if bufferSize < segmentSize {
		bufferSize = segmentSize
	}
	if bufferSize > 16<<20 {
		bufferSize = 16 << 20
	}
	bufferSize -= bufferSize % segmentSize
	if bufferSize <= 0 {
		bufferSize = segmentSize
	}

	var onProgress goja.Callable
	if progressValue, ok := options["onProgress"]; ok {
		if callable, ok := goja.AssertFunction(r.vm.ToValue(progressValue)); ok {
			onProgress = callable
		}
	}

	input, err := os.Open(inputPath)
	if err != nil {
		return r.jsError("failed to open input file: %v", err)
	}
	defer input.Close()

	total := int64(0)
	if stat, statErr := input.Stat(); statErr == nil {
		total = stat.Size()
	}

	unlock := lockDownloadOutputPath(outputPath)
	defer unlock()

	stagedPath := stagedDownloadPath(outputPath)
	_ = os.Remove(stagedPath)
	output, err := os.Create(stagedPath)
	if err != nil {
		return r.jsError("failed to create output file: %v", err)
	}
	promoted := false
	defer func() {
		_ = output.Close()
		if !promoted {
			_ = os.Remove(stagedPath)
		}
	}()

	buffer := make([]byte, bufferSize)
	var processed int64
	var segmentIndex int64
	var transformed int64
	lastNotify := time.Time{}

	for {
		if itemID := r.getActiveDownloadItemID(); itemID != "" && isDownloadCancelled(itemID) {
			return r.jsError("download cancelled")
		}

		count, readErr := input.Read(buffer)
		if count > 0 {
			chunk := buffer[:count]
			for offset := 0; offset < count; offset += int(segmentSize) {
				end := offset + int(segmentSize)
				if end > count {
					end = count
				}
				segment := chunk[offset:end]
				fullSegment := len(segment) == int(segmentSize)
				if segmentIndex%every == transformOffset && (fullSegment || transformPartial) {
					if parsedOptions.Mode == "cbc" && len(segment)%blockSize != 0 {
						return r.jsError("selected segment %d is not a multiple of %d bytes", segmentIndex, blockSize)
					}
					if err := transformPatternedSegment(block, parsedOptions.IV, parsedOptions.Mode, operation == "decrypt", segment); err != nil {
						return r.jsError("segment %d: %v", segmentIndex, err)
					}
					transformed++
				}
				segmentIndex++
			}

			if _, err := output.Write(chunk); err != nil {
				return r.jsError("failed to write output file: %v", err)
			}
			processed += int64(count)

			if onProgress != nil && time.Since(lastNotify) >= 150*time.Millisecond {
				lastNotify = time.Now()
				_, _ = onProgress(goja.Undefined(), r.vm.ToValue(processed), r.vm.ToValue(total))
			}
		}
		if readErr != nil {
			if readErr == io.EOF {
				break
			}
			return r.jsError("failed to read input file: %v", readErr)
		}
	}

	if err := output.Sync(); err != nil {
		return r.jsError("failed to sync output file: %v", err)
	}
	if err := output.Close(); err != nil {
		return r.jsError("failed to finalize output file: %v", err)
	}
	if err := os.Rename(stagedPath, outputPath); err != nil {
		return r.jsError("failed to publish output file: %v", err)
	}
	promoted = true
	syncDir(filepath.Dir(outputPath))

	if onProgress != nil {
		_, _ = onProgress(goja.Undefined(), r.vm.ToValue(processed), r.vm.ToValue(total))
	}

	GoLog("[Extension:%s] Patterned transform complete: %d segments, %d transformed -> %s\n", r.extensionID, segmentIndex, transformed, outputPath)

	return r.jsSuccess(map[string]any{
		"path":                 outputPath,
		"bytes_processed":      processed,
		"segments_processed":   segmentIndex,
		"segments_transformed": transformed,
	})
}

func transformPatternedSegment(block cipher.Block, iv []byte, mode string, decrypt bool, segment []byte) error {
	if mode == "ctr" {
		cipher.NewCTR(block, iv).XORKeyStream(segment, segment)
		return nil
	}
	if len(segment)%block.BlockSize() != 0 {
		return fmt.Errorf("segment is not a multiple of %d bytes", block.BlockSize())
	}
	if decrypt {
		cipher.NewCBCDecrypter(block, iv).CryptBlocks(segment, segment)
	} else {
		cipher.NewCBCEncrypter(block, iv).CryptBlocks(segment, segment)
	}
	return nil
}
