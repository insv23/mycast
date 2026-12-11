package main

import (
	"path/filepath"
	"testing"
)

func TestCapsLayerAndRejectedCapsOutput(t *testing.T) {
	if got := modsTitle([]string{"caps"}); got != "Caps Lock" {
		t.Fatalf("modsTitle([caps]) = %q, want %q", got, "Caps Lock")
	}
	if got := modsTitle([]string{"caps", "lshift"}); got != "Caps Lock + 左 Shift" {
		t.Fatalf("modsTitle([caps lshift]) = %q, want %q", got, "Caps Lock + 左 Shift")
	}

	if _, _, ok := parseKeyAction("caps"); ok {
		t.Fatalf("parseKeyAction(caps) = ok, want rejected")
	}
	if _, _, ok := parseKeyAction("caps:a"); ok {
		t.Fatalf("parseKeyAction(caps:a) = ok, want rejected")
	}

	a := &app{
		cfgPath: filepath.Join(t.TempDir(), "bindings.json"),
		config:  &Config{Version: 1},
	}
	svc := Service{a: a}

	if id := svc.AddLayer([]string{"caps"}); id != "caps" {
		t.Fatalf("AddLayer([caps]) = %q, want caps", id)
	}
	if id := svc.AddLayer([]string{"lshift", "caps"}); id != "caps+lshift" {
		t.Fatalf("AddLayer([lshift caps]) = %q, want caps+lshift", id)
	}
	svc.SetOnRelease("caps", "key", "escape")
	svc.SetNote("caps", "@single", "退出插入模式")

	capsLayer, ok := a.item("caps")
	if !ok || capsLayer.OnRelease == nil || capsLayer.OnRelease.Key != "escape" || capsLayer.OnRelease.Text != "退出插入模式" {
		t.Fatalf("caps layer onRelease = %+v, want escape with note", capsLayer.OnRelease)
	}

	// Updating the action preserves the existing note.
	svc.SetOnRelease("caps", "key", "f19")
	capsLayer, _ = a.item("caps")
	if capsLayer.OnRelease.Key != "f19" || capsLayer.OnRelease.Text != "退出插入模式" {
		t.Fatalf("after action change onRelease = %+v, want f19 preserving note", capsLayer.OnRelease)
	}

	// Resetting a blocked or bound key with a note turns it back into a pass-through note.
	svc.SetBinding("caps", "q", "block", "")
	svc.SetNote("caps", "q", "全局占用")
	svc.ResetAction("caps", "q")
	capsLayer, _ = a.item("caps")
	if got := capsLayer.Keys["q"]; got.Type != "note" || got.Text != "全局占用" {
		t.Fatalf("after reset key q = %+v, want note 全局占用", got)
	}

	// Resetting a key without a note removes the entry cleanly.
	svc.SetBinding("caps", "w", "key", "f19")
	svc.ResetAction("caps", "w")
	capsLayer, _ = a.item("caps")
	if _, exists := capsLayer.Keys["w"]; exists {
		t.Fatalf("after reset without note key w still exists: %+v", capsLayer.Keys["w"])
	}
}

func TestExtendedAndMediaKeyActions(t *testing.T) {
	for _, key := range []string{"f13", "f18", "f19", "forwarddelete", "home", "playpause", "volumeup", "kpenter"} {
		mods, gotKey, ok := parseKeyAction(key)
		if !ok || len(mods) != 0 || gotKey != key {
			t.Fatalf("parseKeyAction(%q) = (%v, %q, %v), want ([], %q, true)", key, mods, gotKey, ok, key)
		}
	}
}
