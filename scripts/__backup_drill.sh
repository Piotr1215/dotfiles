#!/usr/bin/env bash
set -eo pipefail

# Keep all restored data in a fresh local scratch directory, never a live path.
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export DRILL_SCRATCH="$T"
export BACKUP_DECOY_EXCLUDES="${BACKUP_DECOY_EXCLUDES:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.backup_decoy_excludes}"
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-/mnt/nas-backup/secure-store}"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-$HOME/.config/restic/password}"
python3 - "$@" <<'PY'
import datetime, fnmatch, json, os, pathlib, random, re, shutil, sqlite3, stat, subprocess, sys, time

home = pathlib.Path(os.environ['HOME'])
nas = pathlib.Path(os.getenv('BACKUP_ROOT', '/mnt/nas-backup'))
tmp = pathlib.Path(os.environ['DRILL_SCRATCH'])
state = pathlib.Path(os.getenv('BACKUP_DRILL_STATE', str(home / '.local/state/backup-drill/last.json')))
task_copy = pathlib.Path(os.getenv('TASK_SNAPSHOT_PATH', str(home / '.local/share/task-backups'))) / 'taskchampion.sqlite3'
drive_mount = pathlib.Path(os.getenv('DRIVE_MOUNT', '/mnt/nvme-backup'))
drive_uuid = os.getenv('DRIVE_UUID', 'd74106d0-1b12-4d65-873d-d69ed3a729e6')
drive_stamp = pathlib.Path(os.getenv('DRIVE_STATE_DIR', str(home / '.local/state/backup-drive'))) / 'last-success'
drive_repo = drive_mount / 'restic/secure-store'
media_sources = [pathlib.Path(p) for p in os.getenv('MEDIA_SOURCES', f'{home}/Videos:{home}/models:{home}/Downloads:{home}/music').split(':') if p]
layers = ['restic', 'envrc', 'home', 'dev', 'task', 'system', 'taskchampion', 'media', 'drive-restic']
if len(sys.argv) == 3 and sys.argv[1] == '--layer' and sys.argv[2] in layers:
    selected = [sys.argv[2]]
elif len(sys.argv) == 1:
    selected = layers
else:
    print('usage: __backup_drill.sh [--layer ' + '|'.join(layers) + ']', file=sys.stderr)
    sys.exit(2)

# Run a read-only command without exposing diagnostic output containing paths or secrets.
def run(*args, timeout=300):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f'{args[0]} failed (exit {result.returncode})')
    return result.stdout

# Inspect an SQLite copy in read-only mode and count its task rows.
def database(path):
    with sqlite3.connect(path.as_uri() + '?mode=ro&immutable=1', uri=True) as db:
        check = db.execute('pragma integrity_check').fetchall()
        if check != [('ok',)]:
            raise RuntimeError('SQLite integrity_check failed')
        return db.execute('select count(*) from tasks').fetchone()[0]

# Compare stable files after first copying them into scratch.
def compare(source, mirror, dest, fetch=shutil.copyfile):
    before = source.stat()
    fetch(mirror, dest)
    import filecmp
    if not filecmp.cmp(source, dest, shallow=False):
        raise RuntimeError(f'restored file differs from live file: {source}')
    after = source.stat()
    if (before.st_mtime_ns, before.st_size) != (after.st_mtime_ns, after.st_size):
        raise RuntimeError('live file changed during comparison')

# Read the same literal decoy paths used by both restic snapshots.
def decoy_paths():
    paths = set()
    prefix = '${BACKUP_SOURCE_HOME}/'
    for line in pathlib.Path(os.environ['BACKUP_DECOY_EXCLUDES']).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        if not line.startswith(prefix) or any(c in line for c in '*?[]\\') or '..' in pathlib.PurePosixPath(line[len(prefix):]).parts:
            raise RuntimeError('invalid decoy exclusion')
        paths.add(home / line[len(prefix):])
    if not paths:
        raise RuntimeError('decoy exclusion list is empty')
    return paths

# Pick random eligible regular files without following links out of the mirror.
def mirror_check(name):
    mirror = nas / name
    live = home if name == 'home' else home / 'dev'
    stamp = 0
    try:
        label = 'system files' if name == 'home' else 'dev folder'
        for line in (home / 'backup.log').read_text().splitlines():
            if f'{label} backup completed successfully' in line:
                stamp = max(stamp, int(time.mktime(time.strptime(line[1:20], '%Y-%m-%d %H:%M:%S'))))
    except (OSError, ValueError):
        pass
    if not stamp:
        stamp = int((home / '.local/state/backup-last-success').read_text().strip())
    if not mirror.is_dir() or stamp <= 0:
        raise RuntimeError('mirror or successful nightly timestamp missing')
    excluded = decoy_paths() if name == 'home' else set()
    sample = []
    for root, dirs, files in os.walk(mirror, followlinks=False):
        # These home-mirror destinations are populated from other sources by
        # __backup.sh, or generated there, rather than mirrored from ~/.
        if name == 'home' and pathlib.Path(root) == mirror:
            dirs[:] = [d for d in dirs if d not in {'cron', 'systemd_backup', 'obs', 'argos', 'tlp', 'zoxide', 'eve-preview-manager'}]
            files = [f for f in files if f != 'pop_os_settings_backup.ini']
        random.shuffle(dirs)
        random.shuffle(files)
        for file in files:
            p = pathlib.Path(root) / file
            source = live / p.relative_to(mirror)
            if source in excluded:
                continue
            try:
                if p.is_symlink() or not p.is_file() or source.is_symlink() or not source.is_file() or source.stat().st_mtime >= stamp:
                    continue
                sample.append((source, p))
                if len(sample) == 5:
                    break
            except OSError:
                continue
        if len(sample) == 5:
            break
    if len(sample) < 5:
        raise RuntimeError(f'only {len(sample)} eligible files; need 5')
    for i, (source, p) in enumerate(sample):
        compare(source, p, tmp / f'{name}-{i}')
    return '5 restored files match'

# Restore the newest copy of the task DB and sample three files from the newest nightly snapshot.
# Without a repo this reads RESTIC_REPOSITORY (the NAS); the drive copy passes its own.
def restic_check(repo=None):
    restic = ('restic', '-r', str(repo)) if repo else ('restic',)
    snapshots = json.loads(run(*restic, 'snapshots', '--no-lock', '--json'))
    nightly = [s for s in snapshots if str(task_copy.parent) in [p.rstrip('/') for p in s.get('paths', [])] and 'browser' not in s.get('tags', [])]
    nightly.sort(key=lambda s: s['time'], reverse=True)
    if not nightly:
        raise RuntimeError('no nightly snapshot contains the task backup directory')
    containing = [s for s in snapshots if any(str(task_copy) == p.rstrip('/') or str(task_copy).startswith(p.rstrip('/') + '/') for p in s.get('paths', []))]
    containing.sort(key=lambda s: s['time'], reverse=True)
    chosen = None
    for snap in containing:
        listing = run(*restic, 'ls', '--no-lock', '--json', snap['id'], str(task_copy.parent))
        if any(x.get('path') == str(task_copy) and x.get('type') == 'file' for x in map(json.loads, listing.splitlines())):
            chosen = snap
            break
    if chosen is None:
        raise RuntimeError('task DB not found in snapshots')
    run(*restic, 'restore', '--no-lock', chosen['id'], '--target', str(tmp), '--include', str(task_copy))
    rows = database(tmp / str(task_copy).lstrip('/'))
    snap = nightly[0]
    cutoff = datetime.datetime.fromisoformat(snap['time'].replace('Z', '+00:00')).timestamp()
    excluded = decoy_paths()
    # Reservoir sampling avoids storing the full potentially large listing.
    proc = subprocess.Popen([*restic, 'ls', '--no-lock', '--json', '--recursive', snap['id']], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    candidates = []
    seen = 0
    for line in proc.stdout:
        node = json.loads(line)
        path = node.get('path', '')
        if node.get('type') != 'file' or not 0 < node.get('size', 0) <= 1048576 or not path.startswith(str(home) + '/') or any(c in path for c in '*?[]\\\n'):
            continue
        p = pathlib.Path(path)
        if p in excluded:
            continue
        try:
            if p.is_symlink() or not p.is_file() or p.stat().st_mtime >= cutoff:
                continue
        except OSError:
            continue
        seen += 1
        if len(candidates) < 3:
            candidates.append(p)
        else:
            n = random.randrange(seen)
            if n < 3:
                candidates[n] = p
    if proc.wait() != 0:
        raise RuntimeError('restic snapshot listing failed')
    if len(candidates) < 3:
        raise RuntimeError(f'only {len(candidates)} eligible snapshot files; need 3')
    for p in candidates:
        run(*restic, 'restore', '--no-lock', snap['id'], '--target', str(tmp), '--include', str(p))
        restored = tmp / str(p).lstrip('/')
        before = p.stat()
        if before.st_mtime >= cutoff:
            raise RuntimeError('live file changed since snapshot')
        import filecmp
        if not filecmp.cmp(p, restored, shallow=False) or p.stat().st_mtime_ns != before.st_mtime_ns:
            raise RuntimeError('restored snapshot file differs from live file')
    return f'task DB integrity ok, {rows} rows; 3 restored files match'

# Check old, local .envrc files against all snapshots from the latest nightly run.
def envrc_check():
    # A keep-tagged snapshot is a one-off (the nomad state of 21 Nov), not a
    # nightly run; one taken hours after the nightly must not move the window.
    snapshots = [s for s in json.loads(run('restic', 'snapshots', '--no-lock', '--json'))
                 if 'keep' not in (s.get('tags') or [])]
    if not snapshots:
        raise RuntimeError('no snapshots in restic repository')
    timed = [(datetime.datetime.fromisoformat(s['time'].replace('Z', '+00:00')), s) for s in snapshots]
    newest = max(t for t, _ in timed)
    selected = sorted(((t, s) for t, s in timed if t >= newest - datetime.timedelta(hours=6)
                       and 'browser' not in (s.get('tags') or [])), key=lambda item: item[0])
    if not selected:
        raise RuntimeError('no non-browser snapshots in the latest six-hour window')
    start = selected[0][0].timestamp()
    copies = {}
    # Visit older snapshots first so the most recent copy wins when paths overlap.
    for _, snapshot in selected:
        listing = run('restic', 'ls', '--no-lock', '--json', snapshot['id'])
        for line in listing.splitlines():
            node = json.loads(line)
            if node.get('type') == 'file' and node.get('name') == '.envrc':
                copies[node['path']] = (node['size'], node['mtime'])

    # Never enter trees whose copies are skipped below anyway: walking agent
    # worktrees and caches grew to over 300s and timed the layer out (6 Dec).
    # fd globs; a pattern with a slash is anchored at home.
    prune = ['node_modules', 'vendor', '.cache', '*worktree*', '.cargo/registry', 'go/pkg/mod']
    if shutil.which('fd'):
        excludes = [arg for pattern in prune for arg in ('-E', pattern)]
        output = run('fd', '-H', '-I', '-t', 'f', '-g', '.envrc', '--print0', *excludes, str(home))
        paths = (pathlib.Path(os.fsdecode(p)) for p in output.split(b'\0') if p)
    else:
        def walk_error(error):
            raise error
        def walk_paths():
            for root, dirs, files in os.walk(home, followlinks=False, onerror=walk_error):
                rel = pathlib.Path(root).relative_to(home)
                dirs[:] = [d for d in dirs if not any(
                    fnmatch.fnmatch(str(rel / d) if '/' in p else d, p) for p in prune)]
                if '.envrc' in files:
                    yield pathlib.Path(root) / '.envrc'
        paths = walk_paths()
    found = covered = 0
    skipped = {'worktree': 0, 'third-party': 0, 'newer': 0}
    missing, mismatched = [], []
    for path in sorted(paths):
        info = os.stat(path, follow_symlinks=False)
        if path.name != '.envrc' or not stat.S_ISREG(info.st_mode):
            continue
        found += 1
        parts = path.parts
        if ({'node_modules', 'vendor', '.cache'} & set(parts) or '/.cargo/registry/' in str(path)
                or '/go/pkg/mod/' in str(path)):
            skipped['third-party'] += 1
        elif any('worktree' in part for part in parts):
            skipped['worktree'] += 1
        elif info.st_mtime >= start:
            skipped['newer'] += 1
        elif str(path) not in copies:
            missing.append(str(path))
        elif info.st_size != copies[str(path)][0]:
            mismatched.append(str(path))
        else:
            covered += 1
    problems = []
    if missing:
        problems.append(f'{len(missing)} .envrc missing from latest run snapshots: ' + ', '.join(missing[:10]))
    if mismatched:
        problems.append(f'{len(mismatched)} .envrc size mismatch: ' + ', '.join(mismatched[:10]))
    if problems:
        raise RuntimeError('; '.join(problems))
    return (f"{found} .envrc found; {covered} in the latest run's snapshots; "
            f"skipped {skipped['worktree']} worktree, {skipped['third-party']} third-party, "
            f"{skipped['newer']} newer than the run")

# Check files from both state directories in the mirror.
def task_check():
    sources = [home / '.local/state/taskwarrior/briefs', home / '.local/state/gordon']
    try:
        stamp = int((nas / 'taskwarrior-mirror/.dirs-ok-at').read_text().strip())
        if stamp <= 0:
            raise ValueError('invalid timestamp')
    except (OSError, ValueError):
        raise RuntimeError('task state mirror success timestamp missing or invalid') from None
    checked = 0
    for source in sources:
        mirror = nas / 'taskwarrior-mirror/state' / str(source).lstrip('/')
        if not source.is_dir() or not mirror.is_dir():
            raise RuntimeError('task state source or mirror directory missing')
        files = [p for p in source.rglob('*') if p.is_file() and not p.is_symlink() and p.stat().st_mtime < stamp]
        random.shuffle(files)
        for p in files[:3]:
            target = mirror / p.relative_to(source)
            if target.is_symlink() or not target.is_file():
                raise RuntimeError('task state file missing from mirror')
            import filecmp
            before = p.stat()
            if not filecmp.cmp(p, target, shallow=False) or p.stat().st_mtime_ns != before.st_mtime_ns:
                raise RuntimeError('task state mirror differs or changed during comparison')
            checked += 1
    return f'{checked} state files match across briefs and Gordon state'

# Restore and compare fstab from the weekly mirror.
def system_check():
    source = pathlib.Path(os.getenv('BACKUP_FSTAB', '/etc/fstab'))
    compare(source, nas / 'system-backup/etc/fstab', tmp / 'fstab')
    return 'restored fstab matches'

# Restore a fresh TaskChampion database using only the live sync settings.
def server_check():
    settings = {}
    for key in ('sync.server.url', 'sync.server.client_id', 'sync.encryption_secret'):
        try:
            value = run('task', '_get', 'rc.' + key).decode().strip()
        except UnicodeDecodeError:
            raise RuntimeError('TaskChampion sync setting invalid') from None
        if not value or '\n' in value or '\r' in value:
            raise RuntimeError('TaskChampion sync setting missing or invalid')
        settings[key] = value
    taskdata = tmp / 'taskdata'
    taskdata.mkdir(mode=0o700)
    taskrc = tmp / 'taskrc'
    with os.fdopen(os.open(taskrc, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as f:
        for key, value in settings.items():
            f.write(f'{key}={value}\n')
    env = os.environ.copy()
    env.update(TASKRC=str(taskrc), TASKDATA=str(taskdata))
    def task_run(*args, scratch=False):
        result = subprocess.run(('task', 'rc.hooks=off', *args), env=env if scratch else None,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=300)
        if result.returncode:
            raise RuntimeError('task command failed')
        return result.stdout
    def count(scratch):
        total = 0
        for status in ('pending', 'completed'):
            result = task_run('rc.context=', 'status:' + status, 'count', scratch=scratch).strip()
            if not result.isdigit():
                raise RuntimeError('invalid task count')
            total += int(result)
        return total
    task_run('sync', scratch=True)
    restored, live = count(True), count(False)
    delta = int(os.getenv('BACKUP_DRILL_TASK_DELTA', '5'))
    if delta < 0 or abs(restored - live) > delta:
        raise RuntimeError(f'task count differs: restored {restored}, live {live}, limit {delta}')
    return f'restored {restored} tasks from the server, live {live}'

class Skipped(Exception):
    """A layer that is not installed yet: no result is recorded for it."""

class Offline(Skipped):
    """A drive layer whose drive is not connected: its earlier result stays."""

# Run a probe command quietly; None when it cannot start.
def quiet(*args):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None

# 'mounted' when the backup drive is at its mount point with the expected btrfs
# UUID, 'absent' when findmnt finds nothing mounted there, else 'foreign': another
# filesystem, or findmnt could not run, so the drive cannot be shown absent.
def drive_state():
    mount = quiet('findmnt', '-n', '-o', 'UUID,FSTYPE', '--mountpoint', str(drive_mount))
    if mount is None:
        return 'foreign'
    fields = mount.stdout.split()
    if mount.returncode == 0 and fields == [drive_uuid, 'btrfs']:
        return 'mounted'
    return 'foreign' if fields else 'absent'

# The media and drive restic layers exist once the drive job has succeeded once.
# Piotr, 14 Dec: the drive is connected on demand, so an absent drive is the
# expected state and leaves the layers' last proof in place; another filesystem
# at the mount point still fails them.
def drive_gate():
    if not drive_stamp.exists():
        raise Skipped('the drive job has not succeeded yet')
    state = drive_state()
    if state == 'absent':
        raise Offline('drive not connected (on demand)')
    if state != 'mounted':
        raise RuntimeError(f'drive not mounted at {drive_mount} with the expected UUID')

# Restore up to five media files from the drive mirror and compare them with their sources.
def media_check():
    drive_gate()
    stamp = int(drive_stamp.read_text().strip())
    sample = []
    for source_root in random.sample(media_sources, len(media_sources)):
        mirror_root = drive_mount / 'media' / source_root.name
        for root, dirs, files in os.walk(mirror_root, followlinks=False):
            dirs[:] = [d for d in dirs if d != '.attic']
            for file in files:
                p = pathlib.Path(root) / file
                source = source_root / p.relative_to(mirror_root)
                try:
                    if p.is_symlink() or not p.is_file() or source.is_symlink() or not source.is_file() or source.stat().st_mtime >= stamp:
                        continue
                except OSError:
                    continue
                sample.append((source, p))
    if len(sample) < 3:
        raise RuntimeError(f'only {len(sample)} media files older than the last drive run; need 3')
    sample = random.sample(sample, min(5, len(sample)))
    for i, (source, p) in enumerate(sample):
        compare(source, p, tmp / f'media-{i}')
    return f'{len(sample)} restored media files match'

# Check 5% of the drive repo's data, then restore from it as the NAS restic drill does.
def drive_restic_check():
    drive_gate()
    # A fresh-cache check re-reads every tree pack over USB, so it grows with
    # the repo: 214s, 260s, then past the default 300s on 6 Dec. Weekly, so
    # give it room rather than weaken the check.
    run('restic', '-r', str(drive_repo), '--retry-lock', '5m', 'check', '--read-data-subset=5%', timeout=900)
    return 'check of 5% of data ok; ' + restic_check(drive_repo)

checks = {'restic': restic_check, 'envrc': envrc_check, 'home': lambda: mirror_check('home'), 'dev': lambda: mirror_check('dev'), 'task': task_check, 'system': system_check, 'taskchampion': server_check, 'media': media_check, 'drive-restic': drive_restic_check}
try:
    data = json.loads(state.read_text())
except (OSError, ValueError):
    data = {}
data.setdefault('layers', {})
failed = False
failed_names = []
ran = 0
for name in selected:
    start = time.monotonic()
    try:
        detail = checks[name]()
        ok = True
    except Offline as exc:
        # The drive is away most weeks; dropping the result here would erase
        # the last proof of its copies. Not counted as run.
        previous = data['layers'].get(name, {}).get('last_run')
        kept = f"keeping the result from {datetime.datetime.fromtimestamp(previous).strftime('%Y-%m-%d %H:%M')}" if previous else 'no earlier result to keep'
        print(f'{name}: offline: {exc}; {kept}', flush=True)
        continue
    except Skipped as exc:
        # Drop any earlier result so a removed layer cannot keep looking proven.
        data['layers'].pop(name, None)
        print(f'{name}: skipped: {exc}', flush=True)
        continue
    except Exception as exc:
        detail = str(exc)
        ok = False
        failed = True
        failed_names.append(name)
    seconds = round(time.monotonic() - start, 2)
    previous = data['layers'].get(name, {})
    last_run = int(time.time())
    last_success = last_run if ok else previous.get('last_success', previous.get('last_run', 0) if previous.get('ok') is True else 0)
    data['layers'][name] = {'ok': ok, 'detail': detail, 'seconds': seconds, 'last_run': last_run, 'last_success': last_success}
    print(f"{name}: {'ok' if ok else 'FAIL'}: {detail} ({seconds}s)", file=sys.stdout if ok else sys.stderr, flush=True)
    ran += 1
# A run that only skipped layers proves nothing, so it leaves the drill time alone.
if ran:
    data['last_run'] = int(time.time())
state.parent.mkdir(parents=True, exist_ok=True)
# Replacing a unique file in the same directory makes the result atomic.
import tempfile
with tempfile.NamedTemporaryFile(mode='w', dir=state.parent, prefix='.drill-', delete=False) as f:
    json.dump(data, f, indent=2)
    f.write('\n')
os.replace(f.name, state)
if ran and not failed and os.environ.get('CRON_COUNT_FILE'):
    pathlib.Path(os.environ['CRON_COUNT_FILE']).write_text(f'{ran}\n')
# The cron dashboard shows the last line, so name the failed layers there:
# without it a failed drill showed the last layer's "ok" on a red row.
print(f"SUMMARY: ran={ran} ok={ran - len(failed_names)} failed={','.join(failed_names) or 'none'}", flush=True)
sys.exit(1 if failed else 0)
PY
