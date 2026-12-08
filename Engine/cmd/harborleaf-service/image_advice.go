package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"

	"github.com/Sigurd-git/harborleaf/engine/internal/imageadvice"
	"github.com/Sigurd-git/harborleaf/engine/internal/imagecompare"
)

func modelCatalogCommand(ctx context.Context, args []string, output io.Writer) error {
	flags := flag.NewFlagSet("model-catalog", flag.ContinueOnError)
	provider := flags.String("provider", "", "claude or codex")
	tool := flags.String("tool", "", "absolute path to the provider CLI")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("unexpected model-catalog arguments")
	}
	result, err := imageadvice.Catalog(ctx, *provider, *tool)
	if err != nil {
		return err
	}
	return json.NewEncoder(output).Encode(result)
}

func imageAdviceCommand(ctx context.Context, args []string, input io.Reader, output io.Writer) error {
	flags := flag.NewFlagSet("image-advice", flag.ContinueOnError)
	provider := flags.String("provider", "", "claude or codex")
	tool := flags.String("tool", "", "absolute path to the signed-in provider CLI")
	language := flags.String("language", "en", "zh or en")
	model := flags.String("model", "", "optional provider model identifier")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("unexpected image-advice arguments")
	}
	// Three base64-encoded PNG previews, each at most 768 by 768, plus facts.
	limited := &io.LimitedReader{R: input, N: 12 << 20}
	var request struct {
		imagecompare.Review
		Explicit *imagecompare.Review `json:"review"`
		Guidance string               `json:"guidance"`
	}
	decoder := json.NewDecoder(limited)
	if err := decoder.Decode(&request); err != nil || decoder.Decode(new(any)) != io.EOF || limited.N == 0 {
		return errors.New("invalid image review JSON")
	}
	review := request.Explicit
	if review == nil {
		review = &request.Review
	}
	result, err := imageadvice.AskWithGuidance(ctx, *provider, *tool, *language, review, *model, request.Guidance)
	if err != nil {
		return err
	}
	return json.NewEncoder(output).Encode(result)
}

func textAdviceCommand(ctx context.Context, args []string, input io.Reader, output io.Writer) error {
	flags := flag.NewFlagSet("text-advice", flag.ContinueOnError)
	provider := flags.String("provider", "", "claude or codex")
	tool := flags.String("tool", "", "absolute path to the signed-in provider CLI")
	language := flags.String("language", "en", "zh or en")
	model := flags.String("model", "", "optional provider model identifier")
	merge := flags.Bool("merge", false, "prepare a merged draft")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("unexpected text-advice arguments")
	}
	var versions struct {
		Server   *string `json:"server"`
		Local    *string `json:"local"`
		Guidance string  `json:"guidance"`
	}
	decoder := json.NewDecoder(input)
	decoder.DisallowUnknownFields()
	if decoder.Decode(&versions) != nil || decoder.Decode(new(any)) != io.EOF || versions.Server == nil || versions.Local == nil {
		return errors.New("invalid text review JSON")
	}
	result, err := imageadvice.TextWithGuidance(ctx, *provider, *tool, *language, *model, *versions.Server, *versions.Local, *merge, versions.Guidance)
	if err != nil {
		return err
	}
	return json.NewEncoder(output).Encode(result)
}
