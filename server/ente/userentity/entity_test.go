package userentity

import "testing"

func TestLibraryShareEntityValidation(t *testing.T) {
	validID := "ls_123_456"
	if err := (&EntityDataRequest{Type: LibraryShare, ID: &validID}).IsValid(123); err != nil {
		t.Fatalf("valid library share ID rejected: %v", err)
	}

	invalidID := "ls_124_456"
	if err := (&EntityDataRequest{Type: LibraryShare, ID: &invalidID}).IsValid(123); err == nil {
		t.Fatal("library share ID with a different owner accepted")
	}
}

func TestImmichEntityValidation(t *testing.T) {
	if err := (&EntityDataRequest{Type: Immich}).IsValid(123); err != nil {
		t.Fatalf("encrypted Immich record rejected: %v", err)
	}

	id := "immich_chosen"
	if err := (&EntityDataRequest{Type: Immich, ID: &id}).IsValid(123); err == nil {
		t.Fatal("client-chosen Immich ID accepted")
	}
	if err := (EntityType("immich_v2")).IsValid(); err == nil {
		t.Fatal("unrecognized entity type accepted")
	}
}
