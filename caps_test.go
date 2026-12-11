package main

import (
	"path/filepath"
	"testing"
)

func TestCapsLayerAndKeyAction(t *testing.T) {
	if got := modsTitle([]string{"caps"}); got != "Caps Lock" {
		t.Fatalf("modsTitle([caps]) = %q, want %q", got, "Caps Lock")
	}
	if got := modsTitle([]string{"caps", "lshift"}); got != "Caps Lock + 左 Shift" {
		t.Fatalf("modsTitle([caps lshift]) = %q, want %q", got, "Caps Lock + 左 Shift")
	}

	mods, key, ok := parseKeyAction("caps")
	if !ok || len(mods) != 0 || key != "caps" {
		t.Fatalf("parseKeyAction(caps) = (%v, %q, %v), want ([], caps, true)", mods, key, ok)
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
	if id := svc.AddLayer([]string{"lcmd"}); id != "lcmd" {
		t.Fatalf("AddLayer([lcmd]) = %q, want lcmd", id)
	}
	svc.SetOnRelease("lcmd", "key", "caps")

	capsLayer, ok := a.item("caps")
	if !ok || capsLayer.OnRelease == nil || capsLayer.OnRelease.Key != "escape" {
		t.Fatalf("caps layer onRelease = %+v, want escape", capsLayer.OnRelease)
	}
	lcmdLayer, ok := a.item("lcmd")
	if !ok || lcmdLayer.OnRelease == nil || lcmdLayer.OnRelease.Key != "caps" {
		t.Fatalf("lcmd layer onRelease = %+v, want caps", lcmdLayer.OnRelease)
	}
}
