package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeRunner struct {
	power     string
	disabled  bool
	entries   []Wake
	failWrite bool
	calls     []string
}

func (r *fakeRunner) PM(a ...string) (string, error) {
	r.calls = append(r.calls, strings.Join(a, " "))
	switch strings.Join(a, " ") {
	case "-g batt":
		if r.power == "ac" {
			return "Now drawing from 'AC Power'\n", nil
		}
		if r.power == "battery" {
			return "Now drawing from 'Battery Power'\n", nil
		}
		return "unknown", nil
	case "-g":
		v := 0
		if r.disabled {
			v = 1
		}
		return fmt.Sprintf("System-wide power settings:\n SleepDisabled %d\n", v), nil
	case "-a disablesleep 1", "-a disablesleep 0":
		if r.failWrite {
			return "", errors.New("mock pmset failed")
		}
		r.disabled = a[2] == "1"
		return "", nil
	case "-g sched":
		var out strings.Builder
		out.WriteString("Scheduled power events:\n")
		for i, w := range r.entries {
			fmt.Fprintf(&out, " [%d]  %s at %s by '%s'\n", i, w.Kind, time.Unix(w.Timestamp, 0).Format(dateLayout), w.Owner)
		}
		return out.String(), nil
	}
	if len(a) == 4 && a[0] == "schedule" && a[1] == "wakeorpoweron" {
		t, err := time.ParseInLocation(dateLayout, a[2], time.Local)
		if err != nil {
			return "", err
		}
		r.entries = append(r.entries, Wake{Timestamp: t.Unix(), Owner: a[3], Kind: a[1]})
		return "", nil
	}
	if len(a) == 5 && a[0] == "schedule" && a[1] == "cancel" {
		t, err := time.ParseInLocation(dateLayout, a[3], time.Local)
		if err != nil {
			return "", err
		}
		for i, w := range r.entries {
			if w.Timestamp == t.Unix() && w.Kind == a[2] && w.Owner == a[4] {
				r.entries = append(r.entries[:i], r.entries[i+1:]...)
				return "", nil
			}
		}
	}
	return "", fmt.Errorf("unexpected command %v", a)
}

type fakeIdle struct {
	active bool
	fail   bool
}

func (a *fakeIdle) Set(v bool) error {
	if a.fail {
		return errors.New("mock assertion failed")
	}
	a.active = v
	return nil
}
func (a *fakeIdle) Stop() { a.active = false }
func b(v bool) *bool      { return &v }
func testService(t *testing.T, baseline bool) (*Service, *fakeRunner, *fakeIdle) {
	t.Helper()
	r := &fakeRunner{power: "ac", disabled: baseline}
	i := &fakeIdle{}
	path := filepath.Join(t.TempDir(), "state.json")
	cfg, err := loadConfig(path, 501, r)
	if err != nil {
		t.Fatal(err)
	}
	s := &Service{run: r, idle: i, cfg: cfg, path: path, power: "unknown"}
	return s, r, i
}
func TestIdleAssertionCommandKeepsDisplayAndSystemAwake(t *testing.T) {
	cmd := idleAssertionCommand(12345)
	if cmd.Path != "/usr/bin/caffeinate" || strings.Join(cmd.Args[1:], " ") != "-i -d -w 12345" {
		t.Fatalf("unexpected assertion command: %v", cmd.Args)
	}
}

func TestInitialUnmanaged(t *testing.T) {
	s, r, _ := testService(t, true)
	st, err := s.handle(Request{Action: "status"})
	if err != nil {
		t.Fatal(err)
	}
	if !st.Lid.AC || !st.Lid.Battery || !r.disabled || s.cfg.ManagedLid {
		t.Fatal(st, s.cfg)
	}
	for _, c := range r.calls {
		if strings.HasPrefix(c, "-a") {
			t.Fatalf("wrote settings before explicit choice: %v", r.calls)
		}
	}
}
func TestLidAndIdleSourceSwitch(t *testing.T) {
	s, r, i := testService(t, true)
	if _, err := s.handle(Request{Action: "set", Mode: "lid", Power: "battery", Value: b(false)}); err != nil {
		t.Fatal(err)
	}
	if !r.disabled {
		t.Fatal("AC policy unexpectedly changed")
	}
	if _, err := s.handle(Request{Action: "set", Mode: "idle", Power: "battery", Value: b(true)}); err != nil {
		t.Fatal(err)
	}
	if i.active {
		t.Fatal("idle asserted on wrong source")
	}
	r.power = "battery"
	if e := s.reconcile(false); e != nil {
		t.Fatal(e)
	}
	if r.disabled || !i.active {
		t.Fatal("battery policy not applied")
	}
	r.power = "ac"
	if e := s.reconcile(false); e != nil {
		t.Fatal(e)
	}
	if !r.disabled || i.active {
		t.Fatal("AC policy not restored")
	}
	persisted, err := loadConfig(s.path, 501, r)
	if err != nil || !persisted.Baseline || !persisted.ManagedLid || persisted.Lid.Battery || !persisted.Idle.Battery {
		t.Fatal(persisted, err)
	}
	if _, err = loadConfig(s.path, 502, r); err == nil {
		t.Fatal("wrong owner accepted")
	}
}
func TestLidFailureRollsBack(t *testing.T) {
	s, r, _ := testService(t, false)
	r.failWrite = true
	_, err := s.handle(Request{Action: "set", Mode: "lid", Power: "ac", Value: b(true)})
	if err == nil || s.cfg.ManagedLid || r.disabled {
		t.Fatal("not rolled back", s.cfg, err)
	}
	c, e := loadConfig(s.path, 501, r)
	if e != nil || c.ManagedLid {
		t.Fatal(c, e)
	}
}
func TestUnknownSourceFailsSafe(t *testing.T) {
	s, r, i := testService(t, false)
	for _, mode := range []string{"lid", "idle"} {
		if _, err := s.handle(Request{Action: "set", Mode: mode, Power: "ac", Value: b(true)}); err != nil {
			t.Fatal(err)
		}
	}
	r.power = "unknown"
	if s.reconcile(false) == nil {
		t.Fatal("unknown source not reported")
	}
	if r.disabled || i.active {
		t.Fatal("unknown power should allow normal sleep")
	}
}
func TestParseAndOwnedCancel(t *testing.T) {
	now := time.Now()
	ts := now.Add(time.Hour).Truncate(15 * time.Minute).Unix()
	other := Wake{Timestamp: ts, Owner: "com.apple.test", Kind: "wakeorpoweron"}
	r := &fakeRunner{power: "ac", entries: []Wake{other}}
	if e := scheduleWake(r, ts, now); e != nil {
		t.Fatal(e)
	}
	w, e := wakes(r, now)
	if e != nil || len(w) != 2 || w[0].Cancelable || !w[1].Cancelable {
		t.Fatal(w, e)
	}
	if e := scheduleWake(r, ts, now); e == nil {
		t.Fatal("duplicate accepted")
	}
	if e := cancelWake(r, ts, now); e != nil {
		t.Fatal(e)
	}
	if len(r.entries) != 1 || r.entries[0].Owner != other.Owner {
		t.Fatal("other owners' wakes changed", r.entries)
	}
	if e := cancelWake(r, ts, now); e == nil {
		t.Fatal("cancel other owner accepted")
	}
	for _, cmd := range r.calls {
		if strings.Contains(cmd, "cancelall") {
			t.Fatal("cancelall must never be used")
		}
	}
}
func TestWakeInputAndProtocol(t *testing.T) {
	now := time.Now()
	for _, ts := range []int64{now.Add(-time.Hour).Unix(), now.Add(time.Hour).Truncate(15*time.Minute).Unix() + 1, now.AddDate(2, 0, 0).Unix()} {
		if _, e := validateWake(ts, now); e == nil {
			t.Fatal("accepted invalid wake", ts)
		}
	}
	if _, e := parseArgs([]string{"set", "lid", "ac", "yes"}); e == nil {
		t.Fatal("bad bool accepted")
	}
	if _, e := parseArgs([]string{"set", "anything", "ac", "true"}); e == nil {
		t.Fatal("bad mode accepted")
	}
	if _, e := parseArgs([]string{"cancel", "-1"}); e == nil {
		t.Fatal("bad time accepted")
	}
	var q Request
	for _, data := range []string{`{"action":"status","command":"rm"}`, `{"action":"status"} {"action":"schedule"}`} {
		if e := strictDecode([]byte(data), &q); e == nil {
			t.Fatal("accepted invalid data", data)
		}
	}
}
func TestConfigPermission(t *testing.T) {
	s, _, _ := testService(t, false)
	st, e := os.Stat(s.path)
	if e != nil || st.Mode().Perm() != 0600 {
		t.Fatal(st, e)
	}
}

func TestManualMinuteAndHumanCLI(t *testing.T) {
	loc := time.FixedZone("MSK", 3*3600)
	now := time.Date(2026, 12, 24, 12, 30, 30, 0, loc)
	tests := []struct {
		arg    []string
		want   time.Time
		action string
	}{
		{[]string{"wake", "23:42"}, time.Date(2026, 12, 24, 23, 42, 0, 0, loc), "schedule"},
		{[]string{"wake", "03:07"}, time.Date(2026, 12, 25, 3, 7, 0, 0, loc), "schedule"},
		{[]string{"wake", "12:30"}, time.Date(2026, 12, 25, 12, 30, 0, 0, loc), "schedule"},
		{[]string{"wake", "2026-12-25 03:07"}, time.Date(2026, 12, 25, 3, 7, 0, 0, loc), "schedule"},
		{[]string{"wake", "2026-12-25", "03:07"}, time.Date(2026, 12, 25, 3, 7, 0, 0, loc), "schedule"},
		{[]string{"cancel", "2026-12-25 03:07"}, time.Date(2026, 12, 25, 3, 7, 0, 0, loc), "cancel"},
	}
	for _, tc := range tests {
		q, err := parseArgsAt(tc.arg, now)
		if err != nil || q.Timestamp != tc.want.Unix() || q.Action != tc.action {
			t.Fatal(tc.arg, q, err)
		}
	}
	ts := tests[0].want.Unix()
	q, e := parseArgsAt([]string{"schedule", fmt.Sprint(ts)}, now)
	if e != nil || q.Timestamp != ts {
		t.Fatal(q, e)
	}
	q, e = parseArgsAt([]string{"cancel", fmt.Sprint(ts)}, now)
	if e != nil || q.Timestamp != ts {
		t.Fatal(q, e)
	}
	for _, value := range []string{"25:99", "letters", "2:03", "12:60", "2026-02-29 03:07", "2026-12-24 12:00", "2026-12-25 03:07:00", "2026-12-25 3:07", "2027-12-25 03:07"} {
		if _, e := parseArgsAt([]string{"wake", value}, now); e == nil {
			t.Fatalf("invalid value accepted: %s", value)
		}
	}
	if _, e := parseArgsAt([]string{"cancel", "03:07"}, now); e == nil {
		t.Fatal("ambiguous time-only cancel accepted")
	}
}

func TestDSTGapAndAmbiguity(t *testing.T) {
	loc, e := time.LoadLocation("America/New_York")
	if e != nil {
		t.Fatal(e)
	}
	now := time.Date(2026, 10, 31, 12, 0, 0, 0, loc)
	for _, value := range []string{"2026-11-01 01:30", "2027-03-14 02:30"} {
		if _, e := parseArgsAt([]string{"wake", value}, now); e == nil {
			t.Fatal("DST problem accepted", value)
		}
	}
	if _, e := parseArgsAt([]string{"wake", "2026-11-01 03:07"}, now); e != nil {
		t.Fatal(e)
	}
}

func TestFriendlyBoth(t *testing.T) {
	s, r, i := testService(t, false)
	q, e := parseArgs([]string{"idle", "on", "both"})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.handle(q); e != nil || !s.cfg.Idle.AC || !s.cfg.Idle.Battery || !i.active {
		t.Fatal(s.cfg, e)
	}
	q, e = parseArgs([]string{"idle", "off", "battery"})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.handle(q); e != nil || !s.cfg.Idle.AC || s.cfg.Idle.Battery || !i.active {
		t.Fatal(s.cfg, e)
	}
	q, e = parseArgs([]string{"lid", "on", "both"})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.handle(q); e != nil || !s.cfg.Lid.AC || !s.cfg.Lid.Battery || !r.disabled {
		t.Fatal(s.cfg, e)
	}
	q, e = parseArgs([]string{"lid", "off", "both"})
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.handle(q); e != nil || s.cfg.Lid.AC || s.cfg.Lid.Battery || r.disabled {
		t.Fatal(s.cfg, e)
	}
}
