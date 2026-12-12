// Package sbom contains SBOM parsers used by the repo-scan plugin.
package sbom

import (
	"encoding/json"
	"fmt"
	"os"
)

// PackageCount returns the number of packages in an SBOM. Supports SPDX 2.x
// JSON, syft-json, and in-toto Statement envelopes whose predicate is one of
// those formats.
//
// Note: syft-json `artifacts[]` and SPDX `packages[]` are not always the same
// population — syft typically includes more (binaries, libraries) than SPDX
// generators emit. Pick one canonical format upstream if the count needs to
// be comparable across artifacts.
func PackageCount(path string) (int, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, fmt.Errorf("read sbom %s: %w", path, err)
	}
	return packageCountFromBytes(data)
}

func packageCountFromBytes(data []byte) (int, error) {
	var probe map[string]json.RawMessage
	if err := json.Unmarshal(data, &probe); err != nil {
		return 0, fmt.Errorf("parse sbom: %w", err)
	}
	if pred, ok := probe["predicate"]; ok && len(pred) > 0 {
		return packageCountFromBytes(pred)
	}
	if raw, ok := probe["artifacts"]; ok {
		var arr []json.RawMessage
		if err := json.Unmarshal(raw, &arr); err == nil {
			return len(arr), nil
		}
	}
	if raw, ok := probe["packages"]; ok {
		var arr []json.RawMessage
		if err := json.Unmarshal(raw, &arr); err == nil {
			return len(arr), nil
		}
	}
	return 0, fmt.Errorf("unrecognized sbom format")
}
