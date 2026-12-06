package imageadvice

import (
	"bytes"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func TestClaudeModelCatalogResolvesAliasesAndKeepsCLIOrder(t *testing.T) {
	events := []byte(`{"type":"control_response","response":{"request_id":"other","subtype":"error"}}
{"type":"control_response","response":{"request_id":"catalog","subtype":"success","response":{"models":[
{"value":"default","resolvedModel":"family-v2","displayName":"Default"},
{"value":"family","resolvedModel":"family-v2","displayName":"Family","description":"Current version"},
{"value":"fast","displayName":"Fast"},
{"value":"--invalid"},
{"value":"future","resolvedModel":"family-v3","displayName":"Future"}
]}}}`)
	models, err := claudeModels(events)
	want := []CatalogModel{{ID: "family-v2", Name: "Family", Description: "Current version", IsDefault: true},
		{ID: "fast", Name: "Fast"}, {ID: "family-v3", Name: "Future"}}
	if err != nil || !reflect.DeepEqual(models, want) {
		t.Fatalf("models=%+v, err=%v", models, err)
	}
	for _, response := range []string{
		`{"type":"control_response","response":{"request_id":"catalog","subtype":"error"}}`,
		`{"type":"control_response","response":{"request_id":"catalog","subtype":"success","response":{}}}`,
		`{"type":"assistant","message":{}}`,
	} {
		if _, err := claudeModels([]byte(response)); err == nil {
			t.Errorf("accepted incomplete CLI response: %s", response)
		}
	}
}

func TestCodexCatalogPaginationUsesExecutableModelNames(t *testing.T) {
	prologue := `{"id":1,"result":{}} {"method":"account/updated","params":{}}
{"id":2,"result":{"data":[{"model":"one","displayName":"One","isDefault":true},{"model":"invisible","hidden":true}],"nextCursor":"page-two"}}
`
	var input bytes.Buffer
	reply := prologue + `{"id":3,"result":{"data":[{"id":"old-slug","model":"one"},{"id":"picker-id","model":"two","description":"New model"}],"nextCursor":null}}`
	rpc := catalogRPC{json.NewEncoder(&input), json.NewDecoder(strings.NewReader(reply))}
	models, err := listCodexModels(rpc)
	want := []CatalogModel{{ID: "one", Name: "One", IsDefault: true}, {ID: "two", Name: "two", Description: "New model"}}
	if err != nil || !reflect.DeepEqual(models, want) {
		t.Fatalf("models=%+v, err=%v", models, err)
	}
	decoder := json.NewDecoder(&input)
	for _, method := range []string{"initialize", "initialized", "model/list", "model/list"} {
		var call struct {
			ID     int
			Method string
			Params struct{ Cursor string }
		}
		if err := decoder.Decode(&call); err != nil || method != call.Method || (call.ID == 3 && call.Params.Cursor != "page-two") {
			t.Fatalf("unexpected catalog request: %+v (%v)", call, err)
		}
	}
	for _, page := range []string{`{"id":3,"error":{"message":"no access"}}`, `{"id":3,"result":{"data":[],"nextCursor":"page-two"}}`, `{"id":3,"result":{}}`} {
		conn := catalogRPC{json.NewEncoder(&bytes.Buffer{}), json.NewDecoder(strings.NewReader(prologue + page))}
		if models, err := listCodexModels(conn); err == nil || len(models) != 0 {
			t.Fatalf("offered a partial catalog after a failed page: %+v", models)
		}
	}
}

func TestCodexDebugCatalogOnlyOffersVisibleModels(t *testing.T) {
	data := []byte(`{"models":[{"slug":"new","display_name":"New","description":"Visible","visibility":"list","priority":0},{"slug":"secret","visibility":"hide"},{"slug":"--bad","visibility":"list"},{"slug":"new","visibility":"list"},{"slug":"other","visibility":"future"}]}`)
	models, err := codexDebugModels(data)
	want := []CatalogModel{{ID: "new", Name: "New", Description: "Visible"}}
	if err != nil || !reflect.DeepEqual(models, want) {
		t.Fatalf("models=%+v, err=%v", models, err)
	}
	for _, invalid := range []string{`{}`, `{"models":null}`, `{"models":[]`} {
		if _, err := codexDebugModels([]byte(invalid)); err == nil {
			t.Fatalf("accepted invalid catalog %s", invalid)
		}
	}
}
