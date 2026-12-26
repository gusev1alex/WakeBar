// WakeBar: constrained local power-management daemon and command-line client.
// The privileged process only accepts enumerated operations through an owner-only
// Unix socket. It never interprets shell input or runs caller-supplied paths.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	version    = "1.1.6"
	socketDir  = "/var/run/com.wakebar.helper"
	socketPath = socketDir + "/control.sock"
	dataDir    = "/Library/Application Support/WakeBar"
	configPath = dataDir + "/state.json"
	ownerTag   = "com.wakebar.schedule"
	wireLimit  = 4096
	dateLayout = "01/02/06 15:04:05"
)

type Flags struct {
	AC      bool `json:"ac"`
	Battery bool `json:"battery"`
}

func (f Flags) active(power string) bool {
	if power == "ac" {
		return f.AC
	}
	if power == "battery" {
		return f.Battery
	}
	return false
}
func (f *Flags) put(power string, v bool) {
	if power == "ac" || power == "both" {
		f.AC = v
	}
	if power == "battery" || power == "both" {
		f.Battery = v
	}
}

type Wake struct {
	Timestamp  int64  `json:"timestamp"`
	Owner      string `json:"owner"`
	Cancelable bool   `json:"cancelable"`
	Kind       string `json:"-"`
}
type State struct {
	Connected bool   `json:"connected"`
	Power     string `json:"power"`
	Lid       Flags  `json:"lid"`
	Idle      Flags  `json:"idle"`
	Wakes     []Wake `json:"wakes"`
	Message   string `json:"message"`
}
type Config struct {
	OwnerUID   int   `json:"ownerUID"`
	Baseline   bool  `json:"baseline"`
	ManagedLid bool  `json:"managedLid"`
	Lid        Flags `json:"lid"`
	Idle       Flags `json:"idle"`
}
type Request struct {
	Action    string `json:"action"`
	Mode      string `json:"mode,omitempty"`
	Power     string `json:"power,omitempty"`
	Value     *bool  `json:"value,omitempty"`
	Timestamp int64  `json:"timestamp,omitempty"`
}
type Response struct {
	State *State `json:"state,omitempty"`
	Error string `json:"error,omitempty"`
}

type Runner interface {
	PM(args ...string) (string, error)
}
type systemRunner struct{}

func (systemRunner) PM(args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/pmset", args...)
	cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "LC_ALL=C"}
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("pmset %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return string(out), nil
}
func powerSource(r Runner) (string, error) {
	s, err := r.PM("-g", "batt")
	if err != nil {
		return "unknown", err
	}
	switch {
	case strings.Contains(s, "AC Power"):
		return "ac", nil
	case strings.Contains(s, "Battery Power"):
		return "battery", nil
	}
	return "unknown", errors.New("Не удалось определить источник питания (сеть или батарея)")
}

var sleepPattern = regexp.MustCompile(`(?m)^\s*SleepDisabled\s+([01])(?:\s|$)`)

func sleepDisabled(r Runner) (bool, error) {
	s, err := r.PM("-g")
	if err != nil {
		return false, err
	}
	if x := sleepPattern.FindStringSubmatch(s); x != nil {
		return x[1] == "1", nil
	}
	if strings.Contains(s, "System-wide power settings:") || strings.Contains(s, "Currently in use:") {
		return false, nil
	}
	return false, errors.New("Не удалось определить SleepDisabled: неожиданный ответ pmset")
}
func applyLid(r Runner, want bool) error {
	actual, err := sleepDisabled(r)
	if err != nil {
		return err
	}
	if actual == want {
		return nil
	}
	arg := "0"
	if want {
		arg = "1"
	}
	if _, err = r.PM("-a", "disablesleep", arg); err != nil {
		return err
	}
	actual, err = sleepDisabled(r)
	if err != nil {
		return err
	}
	if actual != want {
		return errors.New("macOS не применила параметр SleepDisabled")
	}
	return nil
}

var schedulePattern = regexp.MustCompile(`(?im)^\s*\[\d+\]\s+(wakeorpoweron|wake\s+or\s+power\s+on|wake|poweron|power\s+on)\s+at\s+(\d\d/\d\d/\d\d\s+\d\d:\d\d:\d\d)\s+by\s+['"]([^'"]*)['"]`)

func parseWakes(s string, now time.Time) []Wake {
	result := []Wake{}
	for _, m := range schedulePattern.FindAllStringSubmatch(s, -1) {
		when, err := time.ParseInLocation(dateLayout, m[2], now.Location())
		if err != nil || !when.After(now) {
			continue
		}
		kind := strings.ReplaceAll(strings.ToLower(m[1]), " ", "")
		result = append(result, Wake{Timestamp: when.Unix(), Owner: m[3], Cancelable: m[3] == ownerTag && kind == "wakeorpoweron", Kind: kind})
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].Timestamp < result[j].Timestamp })
	return result
}
func wakes(r Runner, now time.Time) ([]Wake, error) {
	s, err := r.PM("-g", "sched")
	if err != nil {
		return nil, err
	}
	return parseWakes(s, now), nil
}

// A pmset date is a local wall-clock value without a UTC offset. Detect
// repeated local times using nearby real offset transitions, not a hardcoded
// one-hour assumption (some zones change by 30 minutes or two hours).
func ambiguousWall(t time.Time) bool {
	formatted := t.Format(dateLayout)
	_, offset := t.Zone()
	for delta := -36 * time.Hour; delta <= 36*time.Hour; delta += time.Hour {
		_, otherOffset := t.Add(delta).Zone()
		if otherOffset == offset {
			continue
		}
		other := t.Add(time.Duration(offset-otherOffset) * time.Second)
		if other.Format(dateLayout) == formatted {
			return true
		}
	}
	return false
}
func validateWake(ts int64, now time.Time) (time.Time, error) {
	t := time.Unix(ts, 0).In(now.Location())
	if !t.After(now) || t.After(now.AddDate(1, 0, 0)) {
		return t, errors.New("Время пробуждения должно быть в будущем, не более чем через год")
	}
	if t.Second() != 0 {
		return t, errors.New("Укажи время с точностью до минуты, без секунд")
	}
	if ambiguousWall(t) {
		return t, errors.New("Из-за перевода часов время неоднозначно; выбери другое время")
	}
	return t, nil
}

const humanDateLayout = "2006-01-02 15:04"

var humanTimePattern = regexp.MustCompile(`^[0-9]{2}:[0-9]{2}$`)
var humanDatePattern = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}$`)
var unixPattern = regexp.MustCompile(`^[0-9]+$`)

// parseWallTime allows a strict full date, or the next occurrence of HH:mm.
// Reject normalized spring-forward gaps and repeated fall-back times rather
// than silently selecting a different real instant.
func parseWallTime(value string, now time.Time, allowTimeOnly bool) (time.Time, error) {
	if allowTimeOnly && humanTimePattern.MatchString(value) {
		hm, err := time.Parse("15:04", value)
		if err != nil {
			return time.Time{}, errors.New("Неверное время: часы 00–23, минуты 00–59")
		}
		day := now
		if hm.Hour()*60+hm.Minute() <= now.Hour()*60+now.Minute() {
			day = now.AddDate(0, 0, 1)
		}
		value = day.Format("2006-01-02") + " " + value
	}
	if !humanDatePattern.MatchString(value) {
		return time.Time{}, errors.New("Укажи время HH:mm или дату YYYY-MM-DD HH:mm")
	}
	t, err := time.ParseInLocation(humanDateLayout, value, now.Location())
	if err != nil {
		return time.Time{}, errors.New("Неверная дата или время")
	}
	if t.Format(humanDateLayout) != value {
		return time.Time{}, errors.New("Указанное время не существует в местном часовом поясе")
	}
	if ambiguousWall(t) {
		return time.Time{}, errors.New("Из-за перевода часов время неоднозначно; выбери другое время")
	}
	if !t.After(now) {
		return time.Time{}, errors.New("Указанное время уже прошло")
	}
	return t, nil
}

func scheduleWake(r Runner, ts int64, now time.Time) error {
	t, err := validateWake(ts, now)
	if err != nil {
		return err
	}
	list, err := wakes(r, now)
	if err != nil {
		return err
	}
	for _, w := range list {
		if w.Cancelable && w.Timestamp == ts {
			return errors.New("На это время уже назначено пробуждение WakeBar")
		}
	}
	if _, err = r.PM("schedule", "wakeorpoweron", t.Format(dateLayout), ownerTag); err != nil {
		return err
	}
	list, err = wakes(r, now)
	if err != nil {
		return fmt.Errorf("Команда пробуждения отправлена, но проверка не удалась: %w", err)
	}
	for _, w := range list {
		if w.Cancelable && w.Timestamp == ts {
			return nil
		}
	}
	return errors.New("Команда пробуждения отправлена, но pmset не показал событие WakeBar")
}
func cancelWake(r Runner, ts int64, now time.Time) error {
	list, err := wakes(r, now)
	if err != nil {
		return err
	}
	var owned *Wake
	for i := range list {
		if list[i].Timestamp == ts && list[i].Cancelable {
			owned = &list[i]
			break
		}
	}
	if owned == nil {
		return errors.New("Подходящего события WakeBar нет; события других приложений нельзя отменить")
	}
	t := time.Unix(ts, 0).In(now.Location())
	if _, err = r.PM("schedule", "cancel", owned.Kind, t.Format(dateLayout), ownerTag); err != nil {
		return err
	}
	list, err = wakes(r, now)
	if err != nil {
		return fmt.Errorf("Команда отмены отправлена, но проверка не удалась: %w", err)
	}
	for _, w := range list {
		if w.Timestamp == ts && w.Cancelable {
			return errors.New("Команда отмены отправлена, но событие всё ещё в расписании")
		}
	}
	return nil
}

type IdleControl interface {
	Set(bool) error
	Stop()
}
type assertion struct {
	cmd  *exec.Cmd
	done chan error
}

func (a *assertion) Stop() {
	if a.cmd == nil {
		return
	}
	// Process exits on signal or immediately if already exited.
	_ = a.cmd.Process.Kill()
	<-a.done
	a.cmd = nil
	a.done = nil
}

// Keep both the system and display awake while the selected idle policy is
// active. Do not synthesize user input or modify password/screen-lock settings.
// The assertions expire when the child or its owning helper exits.
func idleAssertionCommand(ownerPID int) *exec.Cmd {
	c := exec.Command("/usr/bin/caffeinate", "-i", "-d", "-w", strconv.Itoa(ownerPID))
	c.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "LC_ALL=C"}
	return c
}

func (a *assertion) Set(want bool) error {
	if a.cmd != nil {
		select {
		case <-a.done:
			a.cmd = nil
			a.done = nil
		default:
		}
	}
	if !want {
		a.Stop()
		return nil
	}
	if a.cmd != nil {
		return nil
	}
	c := idleAssertionCommand(os.Getpid())
	if err := c.Start(); err != nil {
		return fmt.Errorf("Не удалось запретить сон при бездействии: %w", err)
	}
	a.cmd = c
	a.done = make(chan error, 1)
	done := a.done
	go func() { done <- c.Wait() }()
	// Catch immediate failure instead of reporting a false successful assertion.
	select {
	case err := <-a.done:
		a.cmd = nil
		a.done = nil
		return fmt.Errorf("caffeinate завершился сразу после запуска: %v", err)
	case <-time.After(80 * time.Millisecond):
	}
	return nil
}

type Service struct {
	mu         sync.Mutex
	run        Runner
	idle       IdleControl
	cfg        Config
	path       string
	power      string
	warning    string
	lastActual *bool
}

func saveConfig(path string, c Config) error {
	b, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".state-")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	if err = f.Chmod(0600); err != nil {
		_ = f.Close()
		return err
	}
	if _, err = f.Write(append(b, '\n')); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return os.Rename(name, path)
}
func loadConfig(path string, uid int, r Runner) (Config, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		baseline, e := sleepDisabled(r)
		if e != nil {
			return Config{}, e
		}
		c := Config{OwnerUID: uid, Baseline: baseline, Lid: Flags{baseline, baseline}}
		return c, saveConfig(path, c)
	}
	if err != nil {
		return Config{}, err
	}
	var c Config
	if err = json.Unmarshal(b, &c); err != nil {
		return c, err
	}
	if c.OwnerUID != uid {
		return c, errors.New("Настройки помощника принадлежат другому пользователю")
	}
	return c, nil
}
func (s *Service) reconcile(force bool) error {
	p, e := powerSource(s.run)
	var errs []string
	if e != nil {
		errs = append(errs, e.Error())
	}
	if s.cfg.ManagedLid {
		want := s.cfg.Lid.active(p) // Unknown source fails safe: allow lid sleep.
		if force || p != s.power || s.lastActual == nil || *s.lastActual != want {
			if err := applyLid(s.run, want); err != nil {
				errs = append(errs, err.Error())
				s.lastActual = nil
			} else {
				s.lastActual = &want
			}
		}
	}
	if err := s.idle.Set(s.cfg.Idle.active(p)); err != nil {
		errs = append(errs, err.Error())
	}
	s.power = p
	if len(errs) > 0 {
		s.warning = strings.Join(errs, "; ")
		return errors.New(s.warning)
	}
	s.warning = ""
	return nil
}
func (s *Service) state() (State, error) {
	w, err := wakes(s.run, time.Now())
	if err != nil {
		return State{}, err
	}
	lid := s.cfg.Lid
	var messages []string
	if !s.cfg.ManagedLid {
		current, e := sleepDisabled(s.run)
		if e != nil {
			return State{}, e
		}
		lid = Flags{current, current}
		messages = append(messages, "SleepDisabled — общесистемная настройка macOS. WakeBar начнёт управлять ею только после изменения режима сна при закрытой крышке.")
	} else if lid.AC || lid.Battery {
		messages = append(messages, "Режим закрытой крышки использует SleepDisabled и также запрещает сон при бездействии от соответствующего источника питания. Работа с закрытой крышкой зависит от Mac и версии macOS.")
	}
	if s.warning != "" {
		messages = append(messages, s.warning)
	}
	return State{true, s.power, lid, s.cfg.Idle, w, strings.Join(messages, " ")}, nil
}
func validateRequest(q Request) error {
	switch q.Action {
	case "status":
		if q.Mode != "" || q.Power != "" || q.Value != nil || q.Timestamp != 0 {
			return errors.New("unexpected status arguments")
		}
	case "set":
		if (q.Mode != "lid" && q.Mode != "idle") || (q.Power != "ac" && q.Power != "battery" && q.Power != "both") || q.Value == nil || q.Timestamp != 0 {
			return errors.New("invalid set arguments")
		}
	case "schedule", "cancel":
		if q.Timestamp <= 0 || q.Mode != "" || q.Power != "" || q.Value != nil {
			return errors.New("invalid wake arguments")
		}
	default:
		return errors.New("invalid action")
	}
	return nil
}
func (s *Service) handle(q Request) (State, error) {
	if err := validateRequest(q); err != nil {
		return State{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	switch q.Action {
	case "set":
		old := s.cfg
		if q.Mode == "lid" {
			if !s.cfg.ManagedLid {
				actual, err := sleepDisabled(s.run)
				if err != nil {
					return State{}, err
				}
				s.cfg.Baseline = actual
				s.cfg.Lid = Flags{actual, actual}
				s.cfg.ManagedLid = true
			}
			s.cfg.Lid.put(q.Power, *q.Value)
		} else {
			s.cfg.Idle.put(q.Power, *q.Value)
		}
		// Persist desired state before application. On failure roll back and
		// explicitly restore the previous policy, including the first opt-in.
		if err := saveConfig(s.path, s.cfg); err != nil {
			s.cfg = old
			return State{}, err
		}
		if err := s.reconcile(true); err != nil {
			before := s.cfg
			s.cfg = old
			revertErr := saveConfig(s.path, old)
			if !old.ManagedLid && before.ManagedLid {
				revertErr = errors.Join(revertErr, applyLid(s.run, before.Baseline))
			}
			revertErr = errors.Join(revertErr, s.reconcile(true))
			return State{}, errors.Join(err, revertErr)
		}
	case "schedule":
		if err := scheduleWake(s.run, q.Timestamp, time.Now()); err != nil {
			return State{}, err
		}
	case "cancel":
		if err := cancelWake(s.run, q.Timestamp, time.Now()); err != nil {
			return State{}, err
		}
	}
	if q.Action != "set" {
		_ = s.reconcile(true)
	}
	return s.state()
}

func strictDecode(b []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errors.New("trailing data")
	}
	return nil
}
func readLine(c net.Conn, limit int) ([]byte, error) {
	b := bufio.NewReader(io.LimitReader(c, int64(limit+1)))
	data, err := b.ReadBytes('\n')
	if err != nil {
		return nil, errors.New("incomplete or oversized request")
	}
	if len(data) > limit {
		return nil, errors.New("oversized request")
	}
	return data, nil
}
func serveConn(c net.Conn, s *Service) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(25 * time.Second))
	b, err := readLine(c, wireLimit)
	var q Request
	var result Response
	if err == nil {
		err = strictDecode(b, &q)
	}
	if err != nil {
		result.Error = err.Error()
	} else {
		state, e := s.handle(q)
		if e != nil {
			result.Error = e.Error()
		} else {
			result.State = &state
		}
	}
	_ = json.NewEncoder(c).Encode(result)
}
func rootDir(path string, mode os.FileMode) error {
	if err := os.MkdirAll(path, mode); err != nil {
		return err
	}
	st, err := os.Lstat(path)
	if err != nil {
		return err
	}
	sys, ok := st.Sys().(*syscall.Stat_t)
	if !ok || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 || sys.Uid != 0 || st.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("unsafe root-owned directory: %s", path)
	}
	return nil
}
func ownerUID(s string) (int, error) {
	n, err := strconv.Atoi(s)
	if err != nil || n < 500 || n > 2147483647 {
		return 0, errors.New("owner UID must be a non-system user (>=500)")
	}
	return n, nil
}
func daemon(uid int) error {
	if os.Geteuid() != 0 {
		return errors.New("daemon requires root; run installer with admin approval")
	}
	if err := rootDir(dataDir, 0700); err != nil {
		return err
	}
	if err := rootDir(socketDir, 0755); err != nil {
		return err
	}
	if st, err := os.Lstat(socketPath); err == nil {
		if st.Mode()&os.ModeSocket == 0 {
			return errors.New("refusing to replace non-socket path")
		}
		// Do not steal a live daemon socket.
		if c, e := net.DialTimeout("unix", socketPath, 250*time.Millisecond); e == nil {
			_ = c.Close()
			return errors.New("helper already running")
		}
		if err = os.Remove(socketPath); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	r := systemRunner{}
	cfg, err := loadConfig(configPath, uid, r)
	if err != nil {
		return err
	}
	s := &Service{run: r, idle: &assertion{}, cfg: cfg, path: configPath, power: "unknown"}
	_ = s.reconcile(true)
	// Restrictive umask ensures there is never a window of world-accessible socket.
	oldMask := syscall.Umask(0077)
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: socketPath, Net: "unix"})
	syscall.Umask(oldMask)
	if err != nil {
		return err
	}
	defer l.Close()
	if err = os.Chown(socketPath, uid, -1); err != nil {
		return err
	}
	if err = os.Chmod(socketPath, 0600); err != nil {
		return err
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	ticker := time.NewTicker(3 * time.Second)
	defer ticker.Stop()
	done := make(chan struct{})
	go func() {
		count := 0
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				count++
				s.mu.Lock()
				_ = s.reconcile(count%10 == 0)
				s.mu.Unlock()
			}
		}
	}()
	slots := make(chan struct{}, 8)
	var wg sync.WaitGroup
	go func() {
		<-stop
		_ = l.Close()
	}()
	for {
		c, e := l.AcceptUnix()
		if e != nil {
			break
		}
		select {
		case slots <- struct{}{}:
			wg.Add(1)
			go func() { defer func() { <-slots; wg.Done() }(); serveConn(c, s) }()
		default:
			_ = c.Close()
		}
	}
	close(done)
	wg.Wait()
	s.mu.Lock()
	s.idle.Stop()
	// Graceful shutdown restores pre-WakeBar lid setting; KeepAlive or next
	// boot re-applies user's stored policy. Explicit uninstall restores too.
	if s.cfg.ManagedLid {
		err = applyLid(s.run, s.cfg.Baseline)
	}
	s.mu.Unlock()
	return err
}
func restore(uid int) error {
	if os.Geteuid() != 0 {
		return errors.New("restore requires administrator")
	}
	c, err := loadConfig(configPath, uid, systemRunner{})
	if err != nil {
		return err
	}
	r := systemRunner{}
	if c.ManagedLid {
		if err = applyLid(r, c.Baseline); err != nil {
			return err
		}
	}
	list, err := wakes(r, time.Now())
	if err != nil {
		return err
	}
	for _, w := range list {
		if w.Cancelable {
			if err = cancelWake(r, w.Timestamp, time.Now()); err != nil {
				return err
			}
		}
	}
	return nil
}

func fallbackStatus(cause error) State {
	r := systemRunner{}
	power, _ := powerSource(r)
	actual, _ := sleepDisabled(r)
	list, _ := wakes(r, time.Now())
	if list == nil {
		list = []Wake{}
	}
	// A disconnected application may show existing events but must not claim
	// it can cancel them.
	for i := range list {
		list[i].Cancelable = false
	}
	return State{false, power, Flags{actual, actual}, Flags{}, list, "Системный помощник WakeBar недоступен. Установи или перезапусти его с правами администратора. " + cause.Error()}
}
func request(q Request) (State, error) {
	c, err := net.DialTimeout("unix", socketPath, 750*time.Millisecond)
	if err != nil {
		if q.Action == "status" {
			return fallbackStatus(err), nil
		}
		return State{}, errors.New("Системный помощник WakeBar недоступен. Сначала установи его с правами администратора.")
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	if err = json.NewEncoder(c).Encode(q); err != nil {
		return State{}, err
	}
	// Status may legitimately include many system events; limit response to 1 MiB.
	b, err := readLine(c, 1024*1024)
	if err != nil {
		return State{}, err
	}
	var resp Response
	if err = strictDecode(b, &resp); err != nil {
		return State{}, err
	}
	if resp.Error != "" {
		return State{}, errors.New(resp.Error)
	}
	if resp.State == nil {
		return State{}, errors.New("Помощник не вернул состояние")
	}
	return *resp.State, nil
}

const helpText = `WakeBar 1.1.6 — управление питанием Mac

  wakebar status                  Состояние в JSON
  wakebar list                    Запланированные пробуждения
  wakebar wake 23:42              Ближайшее 23:42 (сегодня или завтра)
  wakebar wake "2026-12-25 03:07"  Пробуждение в конкретную дату
  wakebar cancel "2026-12-25 03:07" Отменить только событие WakeBar
  wakebar lid on ac               Запрет сна с закрытой крышкой от сети
  wakebar lid off battery         Разрешить сон с крышкой от батареи
  wakebar idle on both            Запрет сна и отключения экрана при бездействии
  wakebar idle off both           Вернуть обычный сон и таймер экрана

Источники питания: ac (сеть), battery (аккумулятор), both (оба).
Время — местное, точность до минуты. События других приложений нельзя отменить.
Команды для программ: set lid|idle ac|battery|both true|false,
schedule <unix-seconds>, cancel <unix-seconds>; возвращают JSON.
Изменение настроек требует установленного системного помощника.`

func parseArgs(args []string) (Request, error) { return parseArgsAt(args, time.Now()) }

func parseArgsAt(args []string, now time.Time) (Request, error) {
	if len(args) == 1 && (args[0] == "status" || args[0] == "list") {
		return Request{Action: "status"}, nil
	}
	if len(args) == 4 && args[0] == "set" {
		if args[3] != "true" && args[3] != "false" {
			return Request{}, errors.New("Значение должно быть true или false")
		}
		v := args[3] == "true"
		q := Request{Action: "set", Mode: args[1], Power: args[2], Value: &v}
		return q, validateRequest(q)
	}
	if len(args) == 3 && (args[0] == "lid" || args[0] == "idle") {
		if args[1] != "on" && args[1] != "off" {
			return Request{}, errors.New("Используй on или off")
		}
		v := args[1] == "on"
		q := Request{Action: "set", Mode: args[0], Power: args[2], Value: &v}
		return q, validateRequest(q)
	}
	if len(args) >= 2 && len(args) <= 3 && (args[0] == "schedule" || args[0] == "cancel" || args[0] == "wake") {
		value := strings.Join(args[1:], " ")
		action := args[0]
		if action == "wake" {
			action = "schedule"
		}
		var ts int64
		var err error
		if unixPattern.MatchString(value) {
			ts, err = strconv.ParseInt(value, 10, 64)
			if err != nil {
				return Request{}, errors.New("Неверное значение Unix-секунд")
			}
		} else if args[0] == "schedule" {
			return Request{}, errors.New("schedule принимает Unix-секунды; для даты используй wake")
		} else {
			t, e := parseWallTime(value, now, args[0] == "wake")
			if e != nil {
				return Request{}, e
			}
			ts = t.Unix()
		}
		q := Request{Action: action, Timestamp: ts}
		if e := validateRequest(q); e != nil {
			return Request{}, e
		}
		if action == "schedule" {
			if _, e := validateWake(ts, now); e != nil {
				return Request{}, e
			}
		}
		return q, nil
	}
	return Request{}, errors.New("Неизвестная команда. Для справки: wakebar --help")
}

func printWakes(state State) {
	if !state.Connected {
		fmt.Println("Помощник недоступен. Отмена событий сейчас невозможна.")
	}
	if len(state.Wakes) == 0 {
		fmt.Println("Нет запланированных пробуждений.")
		return
	}
	fmt.Println("Запланированные пробуждения (местное время):")
	for _, w := range state.Wakes {
		when := time.Unix(w.Timestamp, 0).In(time.Local).Format("2006-01-02 15:04:05")
		label := w.Owner
		if w.Owner == ownerTag {
			label = "WakeBar"
		}
		if w.Cancelable {
			fmt.Printf("%s  —  %s  (отмена: wakebar cancel %d)\n", when, label, w.Timestamp)
		} else {
			fmt.Printf("%s  —  %s  (только просмотр)\n", time.Unix(w.Timestamp, 0).In(time.Local).Format("2006-01-02 15:04:05"), label)
		}
	}
}

func runCLI(args []string) error {
	if len(args) == 0 || (len(args) == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help")) {
		fmt.Println(helpText)
		return nil
	}
	if len(args) == 1 && args[0] == "--version" {
		fmt.Println(version)
		return nil
	}
	if len(args) == 2 && (args[0] == "daemon" || args[0] == "restore") {
		if os.Geteuid() != 0 {
			return errors.New("administrative command requires root")
		}
		uid, err := ownerUID(args[1])
		if err != nil {
			return err
		}
		if args[0] == "daemon" {
			return daemon(uid)
		}
		return restore(uid)
	}
	q, err := parseArgs(args)
	if err != nil {
		return err
	}
	state, err := request(q)
	if err != nil {
		return err
	}
	if args[0] == "list" {
		printWakes(state)
		return nil
	}
	return json.NewEncoder(os.Stdout).Encode(state)
}
func main() {
	if err := runCLI(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
