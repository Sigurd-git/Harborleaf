package nfsserver

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// An optional display alias is exactly one safe UTF-8 path component.
func validExportName(name string) bool {
	if name == "" {
		return true
	}
	if !utf8.ValidString(name) || len(name) > 255 || strings.TrimSpace(name) != name {
		return false
	}
	for _, r := range name {
		if !unicode.IsLetter(r) && !unicode.IsNumber(r) && r != ' ' && r != '_' && r != '-' {
			return false
		}
	}
	return true
}
