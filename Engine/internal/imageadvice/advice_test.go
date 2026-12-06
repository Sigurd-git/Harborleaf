package imageadvice

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/imagecompare"
)

const fixtureReply = `{"recommendation":"undecided","summary":"Each version has a visible difference.","reasons":["The server image is red and the local image is blue.","The file modification time alone cannot establish their purpose."]}`

// Use the test binary as both signed-in CLIs so this test exercises their
// argument and input protocols without sending an image over the network.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && (os.Args[1] == "exec" || os.Args[1] == "-p") {
		if err := providerFixture(os.Args[1:]); err != nil {
			os.Exit(2)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func providerFixture(args []string) error {
	input, err := io.ReadAll(os.Stdin)
	if err != nil {
		return err
	}
	checkPreview := func(data []byte, index int) error {
		if bytes.Contains(data, []byte("private")) {
			return errInvalid
		}
		img, err := png.Decode(bytes.NewReader(data))
		if err != nil {
			return err
		}
		pixel := color.NRGBAModel.Convert(img.At(0, 0)).(color.NRGBA)
		if (index == 0 && pixel.R != 255) || (index == 1 && pixel.B != 255) {
			return errInvalid
		}
		return nil
	}
	if strings.Contains(os.Getenv("LANG"), "custom-model") || strings.HasPrefix(os.Getenv("LANG"), "text-page") {
		flag := "--model"
		if args[0] == "exec" {
			flag = "-m"
		}
		at := slices.Index(args, flag)
		if at < 0 || at+1 == len(args) || args[at+1] != "provider/fixture:beta" {
			return errInvalid
		}
	}
	textMode := strings.HasPrefix(os.Getenv("LANG"), "text-page")
	schemaReply := fixtureReply
	joined := strings.Join(args, " ")
	for _, word := range []string{"private-original", "private-hash", "private-diff"} {
		if bytes.Contains(input, []byte(word)) {
			return errInvalid
		}
	}
	var prompt string
	if args[0] == "-p" {
		if !strings.Contains(joined, "--tools  --safe-mode") || !strings.Contains(joined, "--input-format stream-json") {
			return errInvalid
		}
		var user struct {
			Message struct {
				Content []struct {
					Text   string
					Source struct{ Data string }
				}
			}
		}
		if err := json.Unmarshal(input, &user); err != nil {
			return err
		}
		if (!textMode && len(user.Message.Content) != 3) || (textMode && len(user.Message.Content) != 1) {
			return errInvalid
		}
		prompt = user.Message.Content[0].Text
		for i, block := range user.Message.Content[1:] {
			data, err := base64.StdEncoding.DecodeString(block.Source.Data)
			if err != nil {
				return err
			}
			if err = checkPreview(data, i); err != nil {
				return err
			}
		}
	} else {
		if !strings.Contains(joined, "--sandbox read-only") || !strings.Contains(joined, "features.view_image=false") {
			return errInvalid
		}
		index := 0
		for off, arg := range args {
			if arg == "--image" {
				data, err := os.ReadFile(args[off+1])
				if err != nil {
					return err
				}
				if err = checkPreview(data, index); err != nil {
					return err
				}
				index++
			}
		}
		if (!textMode && index != 2) || (textMode && index != 0) {
			return errInvalid
		}
		prompt = string(input)
	}
	if textMode {
		if args[0] == "exec" {
			_, body, ok := strings.Cut(prompt, "\n\n")
			if !ok {
				return errInvalid
			}
			prompt = body
		}
		var parts struct{ Server, Local string }
		if err := json.Unmarshal([]byte(prompt), &parts); err != nil {
			return err
		}
		if len(parts.Server) > pageBytes || len(parts.Local) > pageBytes || strings.Contains(parts.Server, "FAIL-THE-LAST-PAGE") {
			return errInvalid
		}
		mode := os.Getenv("LANG")
		if strings.Contains(parts.Server, "DO-NOT-SEND-SHARED") || strings.Contains(parts.Local, "DO-NOT-SEND-SHARED") {
			return errInvalid
		}
		if mode == "text-page-merge" || mode == "text-page-both" || mode == "text-page-whitespace" || mode == "text-page-short" {
			merged := parts.Server
			switch mode {
			case "text-page-both":
				merged = parts.Server + parts.Local
			case "text-page-whitespace":
				merged = "  "
			case "text-page-short":
				merged = "x"
			}
			reply, err := json.Marshal(map[string]any{"merged": merged, "summary": "A complete reviewed section.", "reasons": []string{"Fixture kept this server section."}})
			if err != nil {
				return err
			}
			schemaReply = string(reply)
		}
	} else {
		for _, expected := range []string{"fileModificationTimeUTC", "embeddedCaptureTime", "embeddedGenerationTime", "changedPixels"} {
			if !strings.Contains(prompt, expected) {
				return errInvalid
			}
		}
	}
	switch os.Getenv("LANG") {
	case "image-advice-positive-custom-model":
		schemaReply = `{"recommendation":"keepLocal","summary":"Keep the local image.","reasons":["The server preview is uniformly red while the local preview retains a two-color design."]}`
	case "image-advice-output-limit":
		fmt.Print(strings.Repeat("x", 2<<20))
		return nil
	case "image-advice-slow":
		time.Sleep(time.Minute)
	case "image-advice-tool-used":
		if args[0] == "exec" {
			fmt.Println(`{"type":"item.completed","item":{"type":"command_execution"}}`)
		} else {
			fmt.Println(`{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read"}]}}`)
		}
	case "image-advice-bad-reply":
		schemaReply = `{"recommendation":"delete"}`
	}
	if args[0] == "exec" {
		fmt.Println(`{"type":"turn.completed"}`)
		for off, arg := range args {
			if arg == "-o" {
				return os.WriteFile(args[off+1], []byte(schemaReply), 0600)
			}
		}
		return errInvalid
	}
	fmt.Printf("{\"type\":\"result\",\"subtype\":\"success\",\"structured_output\":%s}\n", schemaReply)
	return nil
}

func reviewFixture(t *testing.T) *imagecompare.Review {
	t.Helper()
	side := func(pixel color.NRGBA) imagecompare.Side {
		var imageData bytes.Buffer
		size := 1
		if os.Getenv("LANG") == "image-advice-positive-custom-model" {
			size = 2
		}
		img := image.NewNRGBA(image.Rect(0, 0, size, size))
		for y := range size {
			for x := range size {
				img.SetNRGBA(x, y, pixel)
			}
		}
		if size == 2 && pixel.B == 255 {
			img.SetNRGBA(1, 1, color.NRGBA{R: 255, G: 255, B: 255, A: 255})
		}
		if err := png.Encode(&imageData, img); err != nil {
			t.Fatal(err)
		}
		imageData.WriteString("private location after PNG end")
		return imagecompare.Side{SHA256: "private-hash", Format: "png", ModifiedAt: 1700000000, CapturedAt: "2020:01:01 09:12:13 (EXIF DateTimeOriginal)", GeneratedAt: "2022-02-02 (XMP CreateDate)", Width: size, Height: size, PreviewPNG: base64.StdEncoding.EncodeToString(imageData.Bytes())}
	}
	return &imagecompare.Review{Server: side(color.NRGBA{R: 255, A: 255}), Local: side(color.NRGBA{B: 255, A: 255}), DifferencePNG: "private-diff", Compared: true, TotalPixels: 1, ChangedPixels: 1}
}

func TestReviewedImagesAndTimesReachEachProvider(t *testing.T) {
	tool, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, provider := range []string{"claude", "codex"} {
		t.Run(provider, func(t *testing.T) {
			for _, mode := range []string{"image-advice-ok", "image-advice-custom-model", "image-advice-tool-used", "image-advice-bad-reply", "image-advice-output-limit", "image-advice-slow"} {
				t.Run(mode, func(t *testing.T) {
					t.Setenv("LANG", mode)
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					if mode == "image-advice-slow" {
						var stop context.CancelFunc
						ctx, stop = context.WithTimeout(ctx, 100*time.Millisecond)
						defer stop()
					}
					var model []string
					if mode == "image-advice-custom-model" {
						model = []string{"provider/fixture:beta"}
					}
					advice, err := Ask(ctx, provider, filepath.Clean(tool), "en", reviewFixture(t), model...)
					if mode == "image-advice-ok" || mode == "image-advice-custom-model" {
						if err != nil || advice.Recommendation != "undecided" || len(advice.Reasons) != 2 {
							t.Fatalf("advice: %+v, %v", advice, err)
						}
					} else if err == nil || advice != nil {
						t.Fatalf("unexpected reply %+v", advice)
					}
				})
			}
		})
	}
}

func TestTextReviewsLongLinesAndBothEnds(t *testing.T) {
	tool, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	prefix := strings.Repeat("已核对并保留。\r\n", 9000)
	suffix := "\r\n尾部唯一标记：保留\r\n"
	left := prefix + strings.Repeat("甲", 25000) + "LEFT-UNIQUE" + suffix
	right := prefix + strings.Repeat("乙", 25000) + "RIGHT" + suffix
	for _, provider := range []string{"codex", "claude"} {
		t.Run(provider, func(t *testing.T) {
			t.Setenv("LANG", "text-page-merge")
			result, err := Text(context.Background(), provider, tool, "zh", "provider/fixture:beta", left, right, true)
			if err != nil || result.Merged != left || len(result.Reasons) == 0 {
				t.Fatalf("incomplete draft: %v", err)
			}
			late := prefix + strings.Repeat("甲", 24500) + "FAIL-THE-LAST-PAGE" + suffix
			result, err = Text(context.Background(), provider, tool, "zh", "provider/fixture:beta", late, right, true)
			if err == nil || result != nil {
				t.Fatalf("partial draft escaped: %v", err)
			}
			t.Setenv("LANG", "text-page-choose")
			result, err = Text(context.Background(), provider, tool, "zh", "provider/fixture:beta", left, right, false)
			if err != nil || result.Merged != "" || result.Recommendation != "undecided" {
				t.Fatalf("bad choice: %v", err)
			}
		})
	}
	onlyHere := strings.Repeat("left-only\r\n", 10000)
	result, err := Text(context.Background(), "codex", tool, "en", "", prefix+onlyHere+suffix, prefix+suffix, true)
	if err != nil || result.Merged != prefix+onlyHere+suffix || result.Recommendation != "undecided" {
		t.Fatal("one-sided changes lost", err)
	}
}

func TestPositiveAndUndecidedReviews(t *testing.T) {
	tool, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"image-advice-positive-custom-model", "image-advice-ok"} {
		t.Setenv("LANG", mode)
		advice, err := Ask(context.Background(), "codex", tool, "en", reviewFixture(t), "provider/fixture:beta")
		want := "undecided"
		if mode == "image-advice-positive-custom-model" {
			want = "keepLocal"
		}
		if err != nil || advice.Recommendation != want {
			t.Fatalf("expected %s, got %+v, %v", want, advice, err)
		}
	}
}

func TestShiftedCommonMiddleSentOnceAndLossIsReported(t *testing.T) {
	tool, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("LANG", "text-page-both")
	const sentinel = "DO-NOT-SEND-SHARED-UNIQUE\r\n"
	common := strings.Repeat("重复中段\r\n", 7000) + sentinel + strings.Repeat("重复中段\r\n", 8000)
	left := "A-only\r\n" + strings.Repeat("extra-server-prefix\r\n", 700) + common + "server-tail"
	right := "B-only\r\n" + common + strings.Repeat("extra-local-suffix\r\n", 900) + "local-tail"
	result, err := Text(context.Background(), "codex", tool, "en", "provider/fixture:beta", left, right, true)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(result.Merged, sentinel) != 1 || strings.Count(result.Merged, "重复中段\r\n") != 15000 || !strings.Contains(result.Merged, common) {
		t.Fatal("shifted common span was changed")
	}
	for _, marker := range []string{"A-only", "B-only", "server-tail", "local-tail"} {
		if !strings.Contains(result.Merged, marker) {
			t.Fatalf("missing %q", marker)
		}
	}
	repeated := "shared repeated line\r\n"
	t.Setenv("LANG", "text-page-whitespace")
	lateFailure, err := Text(context.Background(), "codex", tool, "en", "provider/fixture:beta", "one\n"+repeated+"AAA", "one\n"+repeated+"BBB", true)
	if err == nil || lateFailure != nil {
		t.Fatal("blank provider output produced a draft")
	}
	t.Setenv("LANG", "text-page-short")
	short, err := Text(context.Background(), "claude", tool, "en", "provider/fixture:beta", "first very long independent sentence!", "other equally long editable line.", true)
	if err != nil || len(short.Reasons) == 0 || !strings.Contains(short.Reasons[0], "half the length") {
		t.Fatalf("missing omission warning: %+v, %v", short, err)
	}
}
