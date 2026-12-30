package importer

import (
	"archive/zip"
	"bytes"
	"path/filepath"
	"testing"

	"coredeck.local/wa-bridge/internal/store"
)

func TestParseExportText_AndroidAndIOSAndMultiLineAndSystemSkip(t *testing.T) {
	sample := "\uFEFF" +
		"30/12/25, 14.20 - Pesan dan panggilan terenkripsi secara end-to-end. Tidak seorang pun di luar chat ini yang dapat membaca atau mendengarkannya.\n" +
		"30/12/25, 14.21 - Budi: Halo bro!\nIni baris kedua pesan.\nDan baris ketiga.\n" +
		"30/12/2025, 14:22 - Andi: Mantap, siap gas!\n" +
		"12/30/25, 2:25\u202fPM - Budi: Meeting jam 3 sore ya\n" +
		"[30/12/25, 14.30.05] Citra: Oke masuk dari iOS!\n" +
		"30/12/25, 14.31 - Budi menambahkan Citra\n"

	parsed := ParseExportText(sample)
	if len(parsed) != 4 {
		t.Fatalf("expected 4 parsed messages (skipping system lines), got %d: %+v", len(parsed), parsed)
	}
	if parsed[0].Sender != "Budi" || parsed[0].Body != "Halo bro!\nIni baris kedua pesan.\nDan baris ketiga." {
		t.Fatalf("multi-line parse mismatch: %+v", parsed[0])
	}
	if parsed[1].Sender != "Andi" || parsed[1].Body != "Mantap, siap gas!" {
		t.Fatalf("colon time parse mismatch: %+v", parsed[1])
	}
	if parsed[2].Sender != "Budi" || parsed[2].Body != "Meeting jam 3 sore ya" {
		t.Fatalf("US AM/PM narrow-nbsp parse mismatch: %+v", parsed[2])
	}
	if parsed[3].Sender != "Citra" || parsed[3].Body != "Oke masuk dari iOS!" {
		t.Fatalf("iOS bracketed parse mismatch: %+v", parsed[3])
	}
}

func TestImportBytes_TxtAndZipIdempotentAndFTS5(t *testing.T) {
	ms, err := store.Open(filepath.Join(t.TempDir(), "wa-messages.db"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer ms.Close()

	txtContent := "30/12/25, 10.00 - Messages and calls are end-to-end encrypted.\n" +
		"30/12/25, 10.05 - Sinta: Kirim proposal proyek CoreDeck besok ya\n" +
		"30/12/25, 10.06 - Me: Siap, nanti aku kirim PDF-nya!\n"

	// 1. First import from .txt
	res1, err := ImportBytes(ms, "WhatsApp Chat with Sinta.txt", []byte(txtContent), "", "")
	if err != nil {
		t.Fatalf("import txt: %v", err)
	}
	if !res1.OK || res1.ImportedCount != 2 || res1.SkippedDuplicates != 0 || res1.DisplayName != "Sinta" {
		t.Fatalf("unexpected first import result: %+v", res1)
	}

	// 2. Re-importing same .txt inside a .zip MUST skip 100% duplicates idempotently!
	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	f, _ := zw.Create("_chat.txt")
	_, _ = f.Write([]byte(txtContent + "30/12/25, 10.10 - Sinta: Makasih banyak!\n"))
	_ = zw.Close()

	res2, err := ImportBytes(ms, "WhatsApp Chat with Sinta.zip", zipBuf.Bytes(), "", "")
	if err != nil {
		t.Fatalf("import zip: %v", err)
	}
	if !res2.OK || res2.ImportedCount != 1 || res2.SkippedDuplicates != 2 || res2.ChatJID != res1.ChatJID {
		t.Fatalf("expected 1 new + 2 skipped duplicates in same chat %q, got %+v", res1.ChatJID, res2)
	}

	// 3. Verify imported messages are searchable via SQLite FTS5
	fts, err := ms.SearchFTS("proposal", 10)
	if err != nil || len(fts.Messages) != 1 || fts.Messages[0].ChatJID != res1.ChatJID {
		t.Fatalf("expected FTS5 hit for imported message, got %+v err=%v", fts, err)
	}
}
