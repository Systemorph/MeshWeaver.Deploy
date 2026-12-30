"""Behaviour tests of share/job-workspace.py: what it removes, and above all what it does not. Every test has a home of its own."""
import json, os, shutil, subprocess, sys, tempfile, unittest

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "share", "job-workspace.py")
OUTPUTS = ["adapter/*.safetensors", "report.json"]
SCRATCH = ["adapter", "checkpoints", "scratch", "*.bin", "locked"]


class JobWorkspaceTest(unittest.TestCase):
    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="job-workspace-"))
        self.addCleanup(shutil.rmtree, self.home, True)
        self.root = os.path.join(self.home, ".memex-local", "jobs")
        self.dir = os.path.join(self.root, "bench-1")

    def job(self, **changes):
        return dict({"id": "bench-1", "attempt": 1, "state": "Succeeded", "workDirectory": "~/.memex-local/jobs/bench-1",
                     "outputs": OUTPUTS, "scratch": SCRATCH}, **changes)

    def run_tool(self, operation, job, *flags, **env):
        path = os.path.join(self.home, "job.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(job, f)
        done = subprocess.run([sys.executable, "-I", TOOL, operation, path] + list(flags), capture_output=True, text=True,
                              env=dict(os.environ, HOME=self.home, **env))
        self.assertEqual(done.stderr, "")
        return done.returncode, json.loads(done.stdout)

    def write(self, *parts, text="x" * 5000):
        path = os.path.join(self.dir, *parts)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path

    def prepared(self, attempt=1):
        code, answer = self.run_tool("prepare", self.job(state="Running", attempt=attempt), "--apply")
        self.assertEqual(code, 0, answer)
        return answer

    def tree(self, top=None):
        top = top or self.home
        return sorted(os.path.relpath(os.path.join(d, n), top) for d, dirs, files in os.walk(top) for n in dirs + files
                      if n != "job.json")

    def assert_refused(self, job, why, operation="clean"):
        before = self.tree()
        code, answer = self.run_tool(operation, job, "--apply")
        self.assertEqual(code, 2, answer)
        self.assertIn(why, answer["refused"])
        self.assertEqual(self.tree(), before, "a refusal touches nothing")

    def test_clean_removes_the_scratch_and_keeps_the_outputs(self):
        self.assertGreater(self.prepared()["freeBeforeGb"], 0)
        self.write("adapter", "a.safetensors"); self.write("adapter", "optimizer.pt"); self.write("report.json")
        self.write("checkpoints", "step-1", "weights.bin"); self.write("a.bin")
        code, answer = self.run_tool("clean", self.job(), "--apply")
        self.assertEqual((code, answer["failure"], answer["dryRun"]), (0, None, False))
        self.assertEqual(self.tree(self.dir), ["adapter", "adapter/a.safetensors", "report.json"])
        self.assertEqual(answer["removed"], 5)  # the optimizer, the checkpoint in its two directories, a.bin
        self.assertGreater(answer["bytesFreed"], 0)
        self.assertGreater(answer["outputBytes"], 0)
        self.assertGreater(answer["freeAfterGb"], 0)

    def test_what_the_job_did_not_declare_is_left_and_named(self):
        self.prepared()
        for path in ("a.bin", ".hidden", "notes/a.txt", "Checkpoints2/x"):
            self.write(*path.split("/"))
        code, answer = self.run_tool("clean", self.job(), "--apply")
        self.assertEqual((code, answer["removed"], answer["entries"]), (1, 1, ["a.bin"]))
        self.assertEqual(self.tree(self.dir), [".hidden", "Checkpoints2", "Checkpoints2/x", "notes", "notes/a.txt"])
        for name in (".hidden", "notes/a.txt", "Checkpoints2/x"):
            self.assertIn(name, answer["failure"])
        self.write("a.bin")
        before = self.tree()
        code, answer = self.run_tool("clean", self.job(scratch=[]), "--apply")
        self.assertEqual((code, answer["removed"], self.tree()), (1, 0, before), "no declaration, no removal")

    def test_without_apply_nothing_changes(self):
        code, answer = self.run_tool("prepare", self.job(state="Running"))
        self.assertEqual((code, answer["dryRun"], answer["wouldCreate"]), (0, True, True))
        self.assertEqual(self.tree(), [], "a dry run creates nothing")
        self.prepared(); self.write("scratch", "a.bin"); self.write("report.json")
        before = self.tree()
        code, answer = self.run_tool("clean", self.job(), APPLY="1", JOB_WORKSPACE_APPLY="1")
        self.assertEqual((code, answer["dryRun"], answer["wouldRemove"]), (0, True, 2))
        self.assertEqual(answer["entries"], ["scratch/a.bin", "scratch"])
        self.assertNotIn("removed", answer)
        self.assertEqual(self.tree(), before, "a dry run removes nothing")

    def test_a_record_cannot_name_another_path(self):
        self.prepared(); self.write("a.bin")
        for path in ("~/.ollama/models", "~/.memex-local/jobs", "~/.memex-local/jobs/", "~/.memex-local/jobs/bench-2",
                     "~/.memex-local/jobs/../jobs/bench-1", self.dir, "/", "", None):
            self.assert_refused(self.job(workDirectory=path), "not the job's own")
        for job_id in ("", ".", "..", "a/b", "a b", "a.b", "a\n", 7, None):
            self.assert_refused(self.job(id=job_id, workDirectory="~/.memex-local/jobs/%s" % job_id), "job id")

    def test_an_entry_that_leaves_or_names_everything_is_refused(self):
        self.prepared(); self.write("a.bin")
        for output in ("*", "**/*", "../x", "a/../../x", "/etc/hosts", "a//b", "", "a b", 7):
            self.assert_refused(self.job(outputs=[output]), "outputs")
            self.assert_refused(self.job(scratch=[output]), "scratch")
        self.assert_refused(self.job(outputs=["f%d" % i for i in range(21)]), "at most 20")
        self.assert_refused(self.job(outputs="report.json"), "outputs")

    def test_a_job_that_has_not_ended_keeps_its_directory(self):
        self.prepared(); self.write("a.bin")
        for state in ("Admitted", "Running", "Parked", "Dispatched", "succeeded", None):
            self.assert_refused(self.job(state=state), "not ended")

    def test_another_attempts_directory_is_left_alone(self):
        self.prepared(attempt=2); self.write("a.bin")
        self.assert_refused(self.job(attempt=1), "another attempt")
        self.assert_refused(self.job(state="Running", attempt=1), "later attempt", "prepare")
        self.assertEqual(self.run_tool("clean", self.job(attempt=2), "--apply")[0], 0)

    def test_a_directory_it_did_not_create_is_left_alone(self):
        self.write("somebody.txt")
        self.assert_refused(self.job(), "not created by this program")
        self.assert_refused(self.job(state="Running"), "not created by this program", "prepare")

    def test_a_replaced_directory_is_left_alone(self):
        self.prepared()
        os.rename(self.dir, self.dir + "-old")
        self.write("somebody.txt")
        self.assert_refused(self.job(), "another one")

    def test_links_are_removed_and_never_followed(self):
        outside = os.path.join(self.home, "models"); os.mkdir(outside)
        weights = os.path.join(outside, "weights.bin")
        with open(weights, "w", encoding="utf-8") as f:
            f.write("keep me")
        self.prepared()
        os.symlink(outside, os.path.join(self.dir, "models"))
        os.symlink(weights, os.path.join(self.dir, "weights"))
        os.link(weights, os.path.join(self.dir, "second-name"))
        code, answer = self.run_tool("clean", self.job(scratch=["models", "weights", "second-name"]), "--apply")
        self.assertEqual((code, answer["removed"], self.tree(self.dir)), (0, 3, []))
        with open(weights, encoding="utf-8") as f:
            self.assertEqual(f.read(), "keep me")

    def test_a_link_in_place_of_a_directory_is_refused(self):
        outside = os.path.join(self.home, "elsewhere"); os.mkdir(outside)
        open(os.path.join(outside, "a.txt"), "w").close()
        self.prepared()
        os.rename(self.dir, self.dir + "-old"); os.symlink(outside, self.dir)
        self.assert_refused(self.job(), "no plain directory")
        os.rename(self.root, self.root + "-old"); os.symlink(outside, self.root)
        self.assert_refused(self.job(), "no plain directory")
        self.assertTrue(os.path.exists(os.path.join(outside, "a.txt")))

    def test_other_jobs_are_left_alone(self):
        self.prepared(); self.write("a.bin")
        other = os.path.join(self.root, "bench-10"); os.mkdir(other)
        open(os.path.join(other, "a.bin"), "w").close()
        self.assertEqual(self.run_tool("clean", self.job(), "--apply")[0], 0)
        self.assertTrue(os.path.exists(os.path.join(other, "a.bin")))

    def test_what_cannot_be_removed_is_reported_as_a_failure(self):
        self.prepared(); self.write("locked", "a.bin"); self.write("b.bin")
        locked = os.path.join(self.dir, "locked")
        os.chmod(locked, 0o500); self.addCleanup(os.chmod, locked, 0o700)
        code, answer = self.run_tool("clean", self.job(), "--apply")
        self.assertEqual(code, 1)
        self.assertIn("locked/a.bin", answer["failure"])
        self.assertEqual(self.tree(self.dir), ["locked", "locked/a.bin"], "the rest is removed all the same")

    def test_outputs_match_like_paths(self):
        self.prepared()
        for path in ("logs/run-1.txt", "logs/deep/run-2.txt", "Report.JSON", "out/x/y.gguf", "y.gguf", "keep/a/b.bin", "loose.txt"):
            self.write(*path.split("/"))
        job = self.job(outputs=["logs/*.txt", "report.json", "**/*.gguf", "keep"],
                       scratch=["logs", "Report.JSON", "out", "keep", "*.gguf", "loose.txt"])
        self.assertEqual(self.run_tool("clean", job, "--apply")[0], 0)
        self.assertEqual([p for p in self.tree(self.dir) if os.path.isfile(os.path.join(self.dir, p))],
                         ["Report.JSON", "keep/a/b.bin", "logs/run-1.txt", "out/x/y.gguf", "y.gguf"])

    def test_a_job_without_a_directory_and_a_wrong_call_touch_nothing(self):
        self.assert_refused(self.job(), "no directory")
        for argv in ([], ["clean"], ["clean", "--apply"], ["sweep", "job.json"], ["clean", "--apply", "job.json"]):
            self.assertEqual(subprocess.run([sys.executable, "-I", TOOL] + argv, capture_output=True).returncode, 2, argv)


if __name__ == "__main__":
    unittest.main()
