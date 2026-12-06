package imagecompare

import (
	"bytes"
	"encoding/binary"
	"encoding/xml"
	"io"
	"strings"
	"time"
)

type metadata struct {
	orientation         int
	captured, generated string
	animated            bool
}

// Read only whitelisted time and orientation fields. Camera, location, comments
// and other embedded data never enter the generated previews or the AI request.
func readMetadata(r io.ReadSeeker, format string) metadata {
	var m metadata
	if format == "jpeg" {
		if _, err := r.Seek(2, io.SeekStart); err != nil {
			return m
		}
		var one [1]byte
		var length [2]byte
		for {
			if _, err := io.ReadFull(r, one[:]); err != nil || one[0] != 0xff {
				break
			}
			for one[0] == 0xff {
				if _, err := io.ReadFull(r, one[:]); err != nil {
					return m
				}
			}
			marker := one[0]
			if marker == 0xda || marker == 0xd9 {
				break
			}
			if marker == 1 || marker >= 0xd0 && marker <= 0xd7 {
				continue
			}
			if _, err := io.ReadFull(r, length[:]); err != nil {
				break
			}
			n := int(binary.BigEndian.Uint16(length[:])) - 2
			if n < 0 {
				break
			}
			if marker != 0xe1 {
				if _, err := r.Seek(int64(n), io.SeekCurrent); err != nil {
					break
				}
				continue
			}
			block := make([]byte, n)
			if _, err := io.ReadFull(r, block); err != nil {
				break
			}
			if body, ok := bytes.CutPrefix(block, []byte("Exif\x00\x00")); ok {
				m.readTIFF(body)
			}
			if body, ok := bytes.CutPrefix(block, []byte("http://ns.adobe.com/xap/1.0/\x00")); ok {
				m.readXMP(body)
			}
		}
		return m
	}
	if _, err := r.Seek(8, io.SeekStart); err != nil {
		return m
	}
	var header [8]byte
	for {
		if _, err := io.ReadFull(r, header[:]); err != nil {
			break
		}
		n := int64(binary.BigEndian.Uint32(header[:4]))
		kind := string(header[4:])
		if kind == "IEND" {
			break
		}
		if kind == "acTL" {
			m.animated = true
			break
		}
		// Skip image data and oversized metadata without allocating it. The
		// complete original still participates in decoding and the digest.
		if n > 256<<10 || (kind != "eXIf" && kind != "iTXt" && kind != "tEXt") {
			if _, err := r.Seek(n+4, io.SeekCurrent); err != nil {
				break
			}
			continue
		}
		block := make([]byte, n)
		if _, err := io.ReadFull(r, block); err != nil {
			break
		}
		if _, err := r.Seek(4, io.SeekCurrent); err != nil {
			break
		}
		switch kind {
		case "eXIf":
			m.readTIFF(block)
		case "tEXt":
			key, value, ok := bytes.Cut(block, []byte{0})
			if ok && string(key) == "Creation Time" && len(value) < 80 && m.generated == "" {
				m.generated = metadataDate(string(value), "PNG Creation Time")
			}
		case "iTXt":
			key, fields, ok := bytes.Cut(block, []byte{0})
			if !ok || string(key) != "XML:com.adobe.xmp" || len(fields) < 2 || fields[0] != 0 || fields[1] != 0 {
				continue
			}
			_, fields, ok = bytes.Cut(fields[2:], []byte{0})
			if !ok {
				continue
			}
			_, body, ok := bytes.Cut(fields, []byte{0})
			if ok {
				m.readXMP(body)
			}
		}
	}
	return m
}

func metadataDate(raw, source string) string {
	s := strings.TrimSpace(raw)
	for _, format := range []string{time.RFC3339Nano, time.RFC1123Z, "2006:01:02 15:04:05-07:00", "2006:01:02 15:04:05", "2006-01-02T15:04:05", "2006-01-02 15:04:05", "2006-01-02"} {
		if date, err := time.Parse(format, s); err == nil {
			result := date.Format("2006-01-02 15:04:05")
			if format == "2006-01-02" {
				result = s
			}
			if strings.Contains(format, "07") || format == time.RFC1123Z {
				result += " " + date.Format("-07:00")
			}
			return result + " (" + source + ")"
		}
	}
	return ""
}

func (m *metadata) readXMP(data []byte) {
	if len(data) > 256<<10 || m.generated != "" {
		return
	}
	const ns = "http://ns.adobe.com/xap/1.0/"
	decoder := xml.NewDecoder(bytes.NewReader(data))
	for {
		token, err := decoder.Token()
		if err != nil {
			return
		}
		start, ok := token.(xml.StartElement)
		if !ok {
			continue
		}
		var value string
		if start.Name.Space == ns && start.Name.Local == "CreateDate" {
			if err := decoder.DecodeElement(&value, &start); err != nil {
				return
			}
		} else {
			for _, attr := range start.Attr {
				if attr.Name.Space == ns && attr.Name.Local == "CreateDate" {
					value = attr.Value
					break
				}
			}
		}
		if value != "" {
			if d := metadataDate(value, "XMP CreateDate"); d != "" {
				m.generated = d
				return
			}
		}
	}
}

func (m *metadata) readTIFF(data []byte) {
	if len(data) < 8 {
		return
	}
	var order binary.ByteOrder
	switch string(data[:2]) {
	case "II":
		order = binary.LittleEndian
	case "MM":
		order = binary.BigEndian
	default:
		return
	}
	if order.Uint16(data[2:4]) != 42 {
		return
	}
	var subIFD uint32
	var captured, generated, captureZone, generationZone string
	readIFD := func(offset uint32, exif bool) {
		if uint64(offset)+2 > uint64(len(data)) {
			return
		}
		pos := int(offset)
		n := int(order.Uint16(data[pos:]))
		pos += 2
		if n > (len(data)-pos)/12 {
			return
		}
		for i := 0; i < n; i++ {
			e := data[pos+i*12 : pos+(i+1)*12]
			tag, kind, count := order.Uint16(e), order.Uint16(e[2:]), order.Uint32(e[4:])
			if !exif {
				if tag == 0x0112 && kind == 3 && count == 1 {
					v := int(order.Uint16(e[8:]))
					if v >= 1 && v <= 8 {
						m.orientation = v
					}
				}
				if tag == 0x8769 && kind == 4 && count == 1 {
					subIFD = order.Uint32(e[8:])
				}
				continue
			}
			if kind != 2 || count < 1 || count > 48 {
				continue
			}
			var value []byte
			if count <= 4 {
				value = e[8 : 8+int(count)]
			} else {
				start := uint64(order.Uint32(e[8:]))
				end := start + uint64(count)
				if end > uint64(len(data)) {
					continue
				}
				value = data[start:end]
			}
			s := string(bytes.TrimRight(value, "\x00"))
			switch tag {
			case 0x9003:
				captured = s
			case 0x9004:
				generated = s
			case 0x9011:
				captureZone = s
			case 0x9012:
				generationZone = s
			}
		}
	}
	readIFD(order.Uint32(data[4:]), false)
	if subIFD != 0 {
		readIFD(subIFD, true)
	}
	date := func(value, zone, source string) string {
		if len(zone) == 6 {
			if result := metadataDate(value+zone, source); result != "" {
				return result
			}
		}
		return metadataDate(value, source)
	}
	if d := date(captured, captureZone, "EXIF DateTimeOriginal"); d != "" {
		m.captured = d
	}
	if d := date(generated, generationZone, "EXIF DateTimeDigitized"); d != "" {
		m.generated = d
	}
}
