package store

import "os"

// Journal rows are immutable once committed. Load a bounded batch under the
// database lock, then release it before file I/O; newer edits have a later
// generation and cannot alter the upload version being assembled.
func (s *Store) applySnapshotJournal(file *os.File, node, generation int64) error {
	var after int64
	for {
		s.mu.Lock()
		rows, err := s.db.Query(`SELECT seq,offset,length,data FROM chunks WHERE node=? AND generation<=? AND seq>? ORDER BY seq LIMIT 8`, node, generation, after)
		if err != nil {
			s.mu.Unlock()
			return err
		}
		var batch []writeChunk
		for rows.Next() {
			var chunk writeChunk
			if err = rows.Scan(&after, &chunk.offset, &chunk.length, &chunk.data); err != nil {
				break
			}
			batch = append(batch, chunk)
		}
		if err == nil {
			err = rows.Err()
		}
		rows.Close()
		s.mu.Unlock()
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			return nil
		}
		for _, chunk := range batch {
			if chunk.offset < 0 {
				err = file.Truncate(chunk.length)
			} else {
				_, err = file.WriteAt(chunk.data, chunk.offset)
			}
			if err != nil {
				return err
			}
		}
	}
}
