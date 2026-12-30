#!/usr/bin/env python3
"""job-workspace.py — the machine's half of a queue job's work directory (MeshWeaver.Plugins Hosting/FleetMonitoring §5f, #7102).

A queue job that writes on its host gets exactly ONE directory, ~/.memex-local/jobs/<job id>. This program creates it and,
after the job ended, removes what the job itself declared as removable ("scratch"). Nothing else is ever removed.

  prepare <job.json> [--apply]   create the job's directory and measure the free space before the work
  clean   <job.json> [--apply]   remove the declared scratch in it, and measure again

WITHOUT --apply NOTHING IS CREATED OR REMOVED: the answer says what would happen and carries "dryRun": true, so it can never
be reported as a cleanup. There is no setting or variable that turns --apply on.

job.json is the job as the queue holds it: {"id", "attempt", "state", "workDirectory", "outputs", "scratch"}. Outputs stay,
scratch may go, and an output inside scratch stays. Whatever is neither is LEFT and named in "failure".

The answer is one JSON object on stdout. Exit codes: 0 done (or a dry run), 1 something undeclared or unremovable is left,
2 REFUSED: nothing was touched. Python 3.9, standard library. Nothing calls this program yet.

What it can never do:
  * remove something the job did not declare as scratch;
  * leave the job's directory: the path is derived from the id and compared with the record's, every step down is opened
    relative to its parent without following links, and a link is removed as a link;
  * touch a directory it did not create: `prepare` notes the directory's identity beside it, `clean` compares it;
  * touch a directory in use: a job that is admitted, running or parked is refused, and so is another attempt's directory;
  * enter another volume mounted inside the directory.
"""
import errno, json, os, re, stat, sys

ROOT = ("~", ".memex-local", "jobs")
JOB_ID = re.compile(r"[A-Za-z0-9-]{1,200}")
PATTERN = re.compile(r"[A-Za-z0-9._*?-]+(/[A-Za-z0-9._*?-]+)*")
MAX_DECLARED = 20
MAX_DEPTH = 100
LISTED = 50
CLEANABLE = ("Succeeded", "Failed", "Cancelled", "Queued")  # Queued: an attempt ended or lost its lease, and another may follow
OPEN_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


class Refused(Exception):
    """Nothing was touched, and this is why."""


# ── the record ──────────────────────────────────────────────────────────────────────────────────────────────────────────

def read_job(path):
    """The job, checked field by field with the queue's own rules (JobWorkspace.Problem). Raises Refused."""
    try:
        with open(path, encoding="utf-8") as f:
            job = json.load(f)
    except (OSError, ValueError) as e:
        raise Refused("the job cannot be read: %s" % type(e).__name__)
    if not isinstance(job, dict):
        raise Refused("the job is no object")
    job_id, attempt = job.get("id"), job.get("attempt")
    if not (isinstance(job_id, str) and JOB_ID.fullmatch(job_id)):
        raise Refused("the job id has another shape")
    if job.get("workDirectory") != "/".join(ROOT + (job_id,)):
        raise Refused("the work directory is not the job's own one")
    if isinstance(attempt, bool) or not isinstance(attempt, int) or attempt < 1:
        raise Refused("the attempt is no positive number")
    for field in ("outputs", "scratch"):
        declared = job.get(field, [])
        if not isinstance(declared, list) or len(declared) > MAX_DECLARED:
            raise Refused("%s is no list of at most %d" % (field, MAX_DECLARED))
        for pattern in declared:
            why = pattern_problem(pattern)
            if why:
                raise Refused("%s: %s" % (field, why))
    return {"id": job_id, "attempt": attempt, "state": job.get("state"),
            "outputs": job.get("outputs", []), "scratch": job.get("scratch", [])}


def pattern_problem(pattern):
    """Why this is no path or pattern inside the directory, or None."""
    if not isinstance(pattern, str) or len(pattern) > 200 or not PATTERN.fullmatch(pattern):
        return "an entry is no path or pattern inside the work directory"
    if any(part in (".", "..") for part in pattern.split("/")):
        return "an entry leaves the work directory"
    if not re.search(r"[A-Za-z0-9]", pattern):
        return "an entry names everything"
    return None


def matcher(declared, flags=0):
    """parts → whether that entry, or a directory above it, is declared."""
    def segment(part):
        return "".join("[^/]*" if c == "*" else "[^/]" if c == "?" else re.escape(c) for c in part)

    patterns = []
    for pattern in declared:
        parts = pattern.split("/")
        text = ""
        for i, part in enumerate(parts):
            last = i == len(parts) - 1
            if part == "**":
                text += ".+" if last else "(?:[^/]+/)*"
            else:
                text += segment(part) + ("" if last else "/")
        patterns.append(re.compile(text, flags | re.DOTALL))
    return lambda parts: any(p.fullmatch("/".join(parts[:n])) for p in patterns for n in range(1, len(parts) + 1))


# ── the directory ───────────────────────────────────────────────────────────────────────────────────────────────────────

def open_root(create):
    """The jobs root, opened step by step from the home directory without following a link; None when absent and not created."""
    fd = os.open(os.path.expanduser("~"), os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for name in ROOT[1:]:
            if create:
                try:
                    os.mkdir(name, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
            try:
                child = os.open(name, OPEN_DIR, dir_fd=fd)
            except FileNotFoundError:
                return None
            except OSError as e:
                raise Refused("%s is no plain directory (%s)" % (name, errno.errorcode.get(e.errno, e.errno)))
            os.close(fd)
            fd = child
            if os.fstat(fd).st_uid != os.geteuid():
                raise Refused("%s belongs to another user" % name)
        root, fd = fd, None
        return root
    finally:
        if fd is not None:
            os.close(fd)


def open_job(root, job_id):
    """The job's directory, or None when there is none. A link or a file in its place is refused."""
    try:
        return os.open(job_id, OPEN_DIR, dir_fd=root)
    except FileNotFoundError:
        return None
    except OSError as e:
        raise Refused("the job's path is no plain directory (%s)" % errno.errorcode.get(e.errno, e.errno))


def note_name(job_id):
    return "." + job_id + ".json"  # a job id has no dot, so no job's directory can have this name


def read_note(root, job_id):
    """What `prepare` noted about the directory it created, or None."""
    try:
        fd = os.open(note_name(job_id), os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=root)
    except FileNotFoundError:
        return None
    except OSError:
        raise Refused("the note beside the directory cannot be read")
    with os.fdopen(fd, encoding="utf-8") as f:
        try:
            note = json.load(f)
        except ValueError:
            raise Refused("the note beside the directory cannot be read")
    return note if isinstance(note, dict) else {}


def write_note(root, job, directory):
    name, info = note_name(job["id"]), os.fstat(directory)
    fresh = name + ".new"
    fd = os.open(fresh, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=root)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"id": job["id"], "attempt": job["attempt"], "device": info.st_dev, "inode": info.st_ino}, f)
    os.replace(fresh, name, src_dir_fd=root, dst_dir_fd=root)


def require_own(root, job, directory):
    """The note, when it says that this program created exactly this directory for this job. Raises Refused."""
    note, info = read_note(root, job["id"]), os.fstat(directory)
    if note is None:
        raise Refused("the directory was not created by this program")
    if (note.get("id"), note.get("device"), note.get("inode")) != (job["id"], info.st_dev, info.st_ino):
        raise Refused("the directory is another one than the one created for this job")
    if not isinstance(note.get("attempt"), int):
        raise Refused("the note beside the directory cannot be read")
    return note


def free_gb():
    """Free space on the volume of the home directory, in GB of 10^9 bytes: the figure the heartbeat reports."""
    v = os.statvfs(os.path.expanduser("~"))
    return round(v.f_bavail * v.f_frsize / 1e9, 1)


# ── the two operations ──────────────────────────────────────────────────────────────────────────────────────────────────

def prepare(job, apply):
    if job["state"] != "Running":
        raise Refused("only a running job gets a directory")
    answer = {"operation": "prepare", "dryRun": not apply, "id": job["id"], "attempt": job["attempt"], "freeBeforeGb": free_gb()}
    root = open_root(create=apply)
    if root is None:
        return dict(answer, wouldCreate=True), 0
    try:
        directory = open_job(root, job["id"])
        created = directory is None
        if created:
            if not apply:
                return dict(answer, wouldCreate=True), 0
            os.mkdir(job["id"], 0o700, dir_fd=root)
            directory = open_job(root, job["id"])
        try:
            if not created and require_own(root, job, directory)["attempt"] > job["attempt"]:
                raise Refused("the directory belongs to a later attempt")
            if apply:
                write_note(root, job, directory)
            return dict(answer, **{"created" if apply else "wouldCreate": created}), 0
        finally:
            os.close(directory)
    finally:
        os.close(root)


def clean(job, apply):
    if job["state"] not in CLEANABLE:
        raise Refused("the job has not ended")
    answer = {"operation": "clean", "dryRun": not apply, "id": job["id"], "attempt": job["attempt"]}
    root = open_root(create=False)
    if root is None:
        raise Refused("there is no directory for this job")
    try:
        directory = open_job(root, job["id"])
        if directory is None:
            raise Refused("there is no directory for this job")
        try:
            if require_own(root, job, directory)["attempt"] != job["attempt"]:
                raise Refused("the directory belongs to another attempt")
            sweep = Sweep(matcher(job["outputs"], re.IGNORECASE),  # when in doubt about letter case: keep
                          matcher(job["scratch"]), os.fstat(directory).st_dev, apply)
            sweep.empty(directory, ())
        finally:
            os.close(directory)
    finally:
        os.close(root)
    if sweep.undeclared:
        sweep.failures.append("%d not declared and left: %s" % (len(sweep.undeclared), ", ".join(sweep.undeclared[:10])))
    answer.update({"removed" if apply else "wouldRemove": sweep.removed, "bytesFreed": sweep.freed, "outputBytes": sweep.kept,
                   "entries": sweep.entries, "freeAfterGb": free_gb(), "failure": "; ".join(sweep.failures[:3]) or None})
    return answer, 1 if sweep.failures else 0


class Sweep:
    """Removes the declared scratch from one open directory. Every step works relative to an open parent, so a path swapped meanwhile leads nowhere."""

    def __init__(self, keep, scratch, device, apply):
        self.keep, self.scratch, self.device, self.apply = keep, scratch, device, apply
        self.removed = self.freed = self.kept = 0
        self.entries, self.failures, self.undeclared = [], [], []

    def empty(self, fd, above):
        """True when nothing is left in it (or, in a dry run, would be)."""
        try:
            names = sorted(os.listdir(fd))
        except OSError as e:
            return self.failed(above, e)
        return all([self.entry(fd, name, above + (name,)) for name in names])  # a list: every entry is visited

    def entry(self, parent, name, parts):
        try:
            info = os.stat(name, dir_fd=parent, follow_symlinks=False)
            is_dir = stat.S_ISDIR(info.st_mode)
            if self.keep(parts):
                self.kept += self.size(parent, name, info, parts) if is_dir else info.st_blocks * 512
                return False
            declared = self.scratch(parts)
            if is_dir:
                if len(parts) >= MAX_DEPTH:
                    return self.failed(parts, "deeper than %d levels" % MAX_DEPTH)
                child = self.enter(parent, name)
                try:
                    if not self.empty(child, parts):
                        return False
                finally:
                    os.close(child)
                if not declared:
                    return self.left(parts)
                if self.apply:
                    os.rmdir(name, dir_fd=parent)
            elif not declared:
                return self.left(parts)
            elif self.apply:
                os.unlink(name, dir_fd=parent)
        except (OSError, OtherVolume) as e:
            return self.failed(parts, e)
        self.removed += 1
        if info.st_nlink == 1 or is_dir:  # a file with a second name elsewhere frees nothing
            self.freed += info.st_blocks * 512
        if len(self.entries) < LISTED:
            self.entries.append("/".join(parts))
        return True

    def enter(self, parent, name):
        child = os.open(name, OPEN_DIR, dir_fd=parent)
        if os.fstat(child).st_dev != self.device:
            os.close(child)
            raise OtherVolume("another volume is mounted there")
        return child

    def size(self, parent, name, info, parts):
        """The bytes of a kept directory, links not followed, other volumes not entered."""
        total = info.st_blocks * 512
        if len(parts) >= MAX_DEPTH:
            return total
        child = self.enter(parent, name)
        try:
            for inner in os.listdir(child):
                i = os.stat(inner, dir_fd=child, follow_symlinks=False)
                total += self.size(child, inner, i, parts + (inner,)) if stat.S_ISDIR(i.st_mode) else i.st_blocks * 512
        finally:
            os.close(child)
        return total

    def left(self, parts):
        self.undeclared.append("/".join(parts))
        return False

    def failed(self, parts, why):
        text = errno.errorcode.get(why.errno, "error") if isinstance(why, OSError) else str(why)
        self.failures.append("%s: %s" % ("/".join(parts) or "the directory", text))
        return False


class OtherVolume(Exception):
    """A mount point inside the directory."""


def main(argv):
    apply = argv[-1:] == ["--apply"]
    args = argv[:-1] if apply else argv
    if len(args) != 2 or args[0] not in ("prepare", "clean"):
        print("usage: job-workspace.py prepare|clean <job.json> [--apply]", file=sys.stderr)
        return 2
    try:
        if os.geteuid() == 0:
            raise Refused("never as root")
        answer, code = (prepare if args[0] == "prepare" else clean)(read_job(args[1]), apply)
    except Refused as e:
        answer, code = {"operation": args[0], "refused": str(e)}, 2
    except OSError as e:
        answer, code = {"operation": args[0], "failure": errno.errorcode.get(e.errno, type(e).__name__)}, 1
    print(json.dumps(answer))
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
