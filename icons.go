package main

import (
	"encoding/base64"
	"os"
	"sync"
	"time"

	"github.com/egoist/mygo"
)

// drawnIcon is one app's icon as its bundle was on disk when it was read. A
// reinstall replaces the bundle, so the modification time is what tells the
// icon drawn before apart from the one on disk now.
type drawnIcon struct {
	path string
	mod  time.Time
	url  string
}

// icons answers what is installed on this machine and keeps the PNG of each
// icon it has drawn. The list is read from disk whenever it is asked for, so an
// app installed while MyCast runs appears without a restart; a read already on
// its way is joined instead of repeated, and the disk is never read twice at
// once.
type icons struct {
	mu    sync.Mutex
	drawn map[string]drawnIcon
	paths map[string]string
	names map[string]string
	all   []mygo.InstalledApp
	// scanning is the read on its way, nil when none is: its close is what a
	// caller waits on for the list.
	scanning chan struct{}
	// scanned says the disk has been read at least once, so a caller that only
	// needs names or icons can use what is there instead of reading again.
	scanned bool
}

func newIcons() *icons {
	return &icons{
		drawn: map[string]drawnIcon{},
		paths: map[string]string{},
		names: map[string]string{},
	}
}

// start reads the installed apps, or joins the read already running, and
// answers the channel that closes once the list is in.
func (s *icons) start() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.scanning != nil {
		return s.scanning
	}
	done := make(chan struct{})
	s.scanning = done
	go func() {
		s.scan()
		s.mu.Lock()
		s.scanning = nil
		s.mu.Unlock()
		close(done)
	}()
	return done
}

// scan is one read of the disk: the identifiers, names and paths of the apps
// installed now.
func (s *icons) scan() {
	apps, err := mygo.Shell.InstalledApps()
	if err != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.all = apps
	s.scanned = true
	for _, a := range apps {
		s.paths[a.ID] = a.Path
		s.names[a.ID] = a.Name
	}
}

// prewarm starts the read the picker is about to ask for, so the list is ready
// by the time the panel that shows it is drawn.
func (s *icons) prewarm() {
	s.start()
}

// settle joins the read on its way, or the last one. Only a machine that has
// never been read is read here: names and icons ask for what the list already
// knows, and the list keeps itself current.
func (s *icons) settle() {
	s.mu.Lock()
	done, scanned := s.scanning, s.scanned
	s.mu.Unlock()
	if done != nil {
		<-done
		return
	}
	if !scanned {
		<-s.start()
	}
}

func (s *icons) apps() []mygo.InstalledApp {
	<-s.start()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.all
}

func (s *icons) name(id string) string {
	s.settle()
	s.mu.Lock()
	defer s.mu.Unlock()
	if n, ok := s.names[id]; ok {
		return n
	}
	return id
}

// url is an app's icon as a data URL. The bundle on disk decides whether what
// is drawn is still its icon: a reinstall changes the modification time, and
// the stat is cheap enough to ask on every request.
func (s *icons) url(id string) string {
	s.settle()
	s.mu.Lock()
	path := s.paths[id]
	drawn, hit := s.drawn[id]
	s.mu.Unlock()
	if path == "" {
		return ""
	}
	mod := bundleMod(path)
	if hit && drawn.path == path && drawn.mod.Equal(mod) {
		return drawn.url
	}
	png, err := mygo.Shell.FileIcon(path, 128)
	if err != nil || len(png) == 0 {
		return ""
	}
	u := "data:image/png;base64," + base64.StdEncoding.EncodeToString(png)
	s.mu.Lock()
	s.drawn[id] = drawnIcon{path: path, mod: mod, url: u}
	s.mu.Unlock()
	return u
}

// bundleMod is when the bundle at path last changed. An app that is not there
// any more answers the zero time, which matches no icon drawn before.
func bundleMod(path string) time.Time {
	info, err := os.Stat(path)
	if err != nil {
		return time.Time{}
	}
	return info.ModTime()
}

// warm reads the icon of every app the bindings mention, so the first frame
// that shows one does not wait for the disk.
func (s *icons) warm(cfg *Config) {
	s.settle()
	wanted := map[string]bool{}
	var add func(a *Action)
	add = func(a *Action) {
		if a == nil {
			return
		}
		if a.Type == "app" && a.BundleID != "" {
			wanted[a.BundleID] = true
		}
	}
	for _, it := range cfg.Items {
		for _, a := range it.Keys {
			copy := a
			add(&copy)
		}
		add(it.OnRelease)
		add(it.OnDoubleTap)
	}
	for id := range wanted {
		s.url(id)
	}
}
