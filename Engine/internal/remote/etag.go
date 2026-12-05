package remote

import "strings"

// Some DAV servers put an unquoted opaque tag in XML, or literal backslashes
// around HTTP header quotes. Normalize only the enclosing syntax, never the
// opaque token or its weak marker. Invalid tags remain metadata, not conditions.
func normalizeETag(value string) string {
	value = strings.TrimSpace(value)
	weak := strings.HasPrefix(value, "W/")
	prefix := ""
	if weak {
		prefix, value = "W/", strings.TrimSpace(value[2:])
	}
	if len(value) >= 4 && strings.HasPrefix(value, `\"`) && strings.HasSuffix(value, `\"`) {
		value = `"` + value[2:len(value)-2] + `"`
	}
	if value != "" && !strings.ContainsRune(value, '"') {
		quoted := `"` + value + `"`
		if strongETag(quoted) {
			value = quoted
		}
	}
	return prefix + value
}
