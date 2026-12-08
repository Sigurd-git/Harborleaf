package main

import (
	"context"
	"encoding/json"
	"io"
	"time"

	"github.com/Sigurd-git/harborleaf/engine/internal/attachmentarchive"
	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func attachmentArchiveCommand(ctx context.Context, input io.Reader, output io.Writer) error {
	var request struct {
		Config   remote.Config             `json:"remote"`
		ReadOnly bool                      `json:"readOnly"`
		Root     string                    `json:"root"`
		Query    attachmentarchive.Request `json:"query"`
	}
	encoder := json.NewEncoder(output)
	decoder := json.NewDecoder(io.LimitReader(input, 1<<20))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&request); err != nil || decoder.Decode(new(any)) != io.EOF || request.ReadOnly {
		return encoder.Encode(map[string]string{"code": "archive_invalid"})
	}
	ctx, cancel := context.WithTimeout(ctx, 6*time.Hour)
	defer cancel()
	result, err := attachmentarchive.Run(ctx, request.Config, request.Root, request.Query)
	return encoder.Encode(struct {
		attachmentarchive.Result
		Code string `json:"code"`
	}{result, attachmentarchive.ErrorCode(err)})
}
