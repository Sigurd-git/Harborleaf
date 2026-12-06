package imageadvice

import (
	"iter"
	"slices"
	"sort"
	"strings"
)

// A span is an identical run at potentially different byte offsets.
type span struct{ server, local, size int }

// Matching unique lines in increasing order anchors the document even after
// insertions. In the gaps, repeated lines can still match in order. Adjacent
// matches are coalesced, so a common middle section is copied once locally.
func sharedLines(server, local string) []span {
	positions := make(map[string][]int)
	for start, line := range wholeLines(local) {
		positions[line] = append(positions[line], start)
	}
	var unique []span
	counts := make(map[string]int)
	for start, line := range wholeLines(server) {
		if matches := positions[line]; len(matches) == 1 {
			counts[line]++
			if counts[line] == 1 {
				unique = append(unique, span{start, matches[0], len(line)})
			}
		}
	}
	unique = slices.DeleteFunc(unique, func(s span) bool { return counts[server[s.server:s.server+s.size]] != 1 })
	// A longest increasing subsequence of local offsets keeps anchors in
	// document order on both sides, including when blocks have been moved.
	var tails []int
	prev := make([]int, len(unique))
	for i, p := range unique {
		at := sort.Search(len(tails), func(k int) bool { return unique[tails[k]].local >= p.local })
		prev[i] = -1
		if at > 0 {
			prev[i] = tails[at-1]
		}
		if at == len(tails) {
			tails = append(tails, i)
		} else {
			tails[at] = i
		}
	}
	var pins []span
	if len(tails) > 0 {
		for i := tails[len(tails)-1]; i >= 0; i = prev[i] {
			pins = append(pins, unique[i])
		}
		slices.Reverse(pins)
	}
	var result []span
	add := func(p span) {
		if len(result) > 0 {
			last := &result[len(result)-1]
			if last.server+last.size == p.server && last.local+last.size == p.local {
				last.size += p.size
				return
			}
		}
		result = append(result, p)
	}
	var fromServer, fromLocal int
	for _, pin := range append(pins, span{len(server), len(local), 0}) {
		for offset, line := range wholeLines(server[fromServer:pin.server]) {
			matches := positions[line]
			i := sort.SearchInts(matches, fromLocal)
			if i < len(matches) && matches[i]+len(line) <= pin.local {
				add(span{fromServer + offset, matches[i], len(line)})
				fromLocal = matches[i] + len(line)
			}
		}
		if pin.size > 0 {
			add(pin)
		}
		fromServer, fromLocal = pin.server+pin.size, pin.local+pin.size
	}
	return result
}

func wholeLines(text string) iter.Seq2[int, string] {
	return func(yield func(int, string) bool) {
		offset := 0
		for line := range strings.SplitAfterSeq(text, "\n") {
			if !strings.HasSuffix(line, "\n") || !yield(offset, line) {
				return
			}
			offset += len(line)
		}
	}
}

type textParts struct {
	Server string `json:"server"`
	Local  string `json:"local"`
	Before string `json:"before,omitempty"`
	After  string `json:"after,omitempty"`
}

func textSections(server, local, before, after string) iter.Seq[textParts] {
	return func(yield func(textParts) bool) {
		var previousServer, previousLocal int
		for _, s := range append(sharedLines(server, local), span{len(server), len(local), 0}) {
			a, b := server[previousServer:s.server], local[previousLocal:s.local]
			common := server[s.server : s.server+s.size]
			next := contextAfter(common)
			if s.size == 0 {
				next = after
			}
			for a != "" || b != "" {
				p := textParts{Server: textPage(a), Local: textPage(b), Before: before}
				a, b = a[len(p.Server):], b[len(p.Local):]
				if a == "" && b == "" {
					p.After = next
				}
				if !yield(p) {
					return
				}
				before = ""
			}
			if s.size > 0 {
				if !yield(textParts{Server: common, Local: common}) {
					return
				}
				before = contextBefore(common)
			}
			previousServer, previousLocal = s.server+s.size, s.local+s.size
		}
	}
}

// Compare multiplicities as well as content. A warning means original text
// needs inspection: legitimate corrections can also change a line.
func missesText(source, merged string) bool {
	if source == merged {
		return false
	}
	counts := make(map[string]int)
	for line := range strings.SplitSeq(merged, "\n") {
		counts[strings.TrimSpace(line)]++
	}
	for line := range strings.SplitSeq(source, "\n") {
		key := strings.TrimSpace(line)
		if key != "" {
			if counts[key] == 0 {
				return true
			}
			counts[key]--
		}
	}
	return false
}
