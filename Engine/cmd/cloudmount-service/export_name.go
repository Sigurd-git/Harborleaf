package main

import (
	"errors"
	"strings"
	"unicode"
	"unicode/utf8"
)

// An alias names the same virtual root; it is never a remote path or identity.
// Empty preserves the old single-root configuration.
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

func (c *configuration) setExportName(cliName string) error {
	if !validExportName(c.ExportName) || !validExportName(cliName) {
		return errors.New("invalid NFS export name")
	}
	if cliName != "" {
		if c.ExportName != "" && c.ExportName != cliName {
			return errors.New("NFS export name differs between configuration and CLI")
		}
		c.ExportName = cliName
	}
	return nil
}
