"""Ansible callback plugin that generates Cobertura XML task-level coverage."""

from __future__ import annotations

import os
import time
import xml.etree.ElementTree as ET
from xml.etree.ElementTree import Element, ElementTree, SubElement

from ansible.plugins.callback import CallbackBase

DOCUMENTATION = """
    name: coverage_reporter
    type: aggregate
    short_description: Generate Cobertura XML task-coverage report
    description:
        - Records which Ansible tasks execute (file + line) and writes a
          Cobertura XML report so Codecov (or any compatible tool) can
          visualise playbook task coverage.
    requirements:
        - Enable via callbacks_enabled or ANSIBLE_CALLBACKS_ENABLED
    options:
        output_path:
            description: Path to write the Cobertura XML file.
            default: coverage.xml
            env:
                - name: ANSIBLE_COVERAGE_OUTPUT
"""


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = "aggregate"
    CALLBACK_NAME = "coverage_reporter"
    CALLBACK_NEEDS_ENABLED = True

    def __init__(self):
        super().__init__()
        self._executed: dict[str, set[int]] = {}
        self._project_root: str | None = None
        self._output_path = os.environ.get("ANSIBLE_COVERAGE_OUTPUT", "coverage.xml")

    def v2_playbook_on_start(self, playbook):
        # The repo root, not the playbook's directory: a playbook under test/
        # would otherwise make the scan miss every real playbook.
        path = os.path.dirname(os.path.abspath(playbook._file_name))
        while not os.path.exists(os.path.join(path, "vars.yml")):
            parent = os.path.dirname(path)
            if parent == path:
                path = os.path.dirname(os.path.abspath(playbook._file_name))
                break
            path = parent
        self._project_root = path

    # A task counts as covered only once it has *run* on some host: ok,
    # changed or failed (failed_when/ignore_errors included). Counting the
    # task-start event instead also credited tasks that every run skipped —
    # which made the whole disconnected path, imported by 01 under
    # `when: sno_disconnected`, look covered without ever executing.
    def v2_runner_on_ok(self, result):
        self._record(result._task)

    def v2_runner_on_failed(self, result, ignore_errors=False):
        self._record(result._task)

    # meta tasks (end_play, flush_handlers, ...) produce no runner result.
    def v2_playbook_on_task_start(self, task, is_conditional):
        if task.action in ("meta", "ansible.builtin.meta"):
            self._record(task)

    def _record(self, task):
        path_str = task.get_path()
        if ":" not in path_str:
            return
        filepath, line_str = path_str.rsplit(":", 1)
        try:
            line_num = int(line_str)
        except ValueError:
            return
        filepath = os.path.abspath(filepath)
        self._executed.setdefault(filepath, set()).add(line_num)

    def v2_playbook_on_stats(self, stats):
        if not self._project_root:
            return
        all_tasks = self._scan_task_lines()
        self._write_cobertura(all_tasks)

    # ------------------------------------------------------------------
    # Task-line scanner
    # ------------------------------------------------------------------

    # What counts as product code: the playbooks at the repo root (minus the
    # test-*.yml harnesses, which would otherwise score themselves) and the
    # task files under tasks/ that they import. Everything under test/ and
    # .github/ is harness, and verify/ holds vars files only.
    def _scan_task_lines(self) -> dict[str, list[int]]:
        result: dict[str, list[int]] = {}
        root = self._project_root
        candidates = []
        for fname in sorted(os.listdir(root)):
            if fname.endswith((".yml", ".yaml")) and not fname.startswith((".", "test-")):
                candidates.append((os.path.join(root, fname), "playbook"))
        tasks_dir = os.path.join(root, "tasks")
        if os.path.isdir(tasks_dir):
            for dirpath, _dirs, files in os.walk(tasks_dir):
                for fname in sorted(files):
                    if fname.endswith((".yml", ".yaml")):
                        candidates.append((os.path.join(dirpath, fname), "tasks"))
        for fpath, kind in candidates:
            lines = self._task_lines_in(fpath, kind)
            if lines:
                result[fpath] = lines
        return result

    # Keys of a play that hold task lists.
    _TASK_SECTIONS = ("pre_tasks", "tasks", "post_tasks", "handlers")
    # Static imports are resolved at parse time and never reach
    # v2_playbook_on_task_start, so they could never be marked as run.
    _STATIC_IMPORTS = {
        "import_tasks", "ansible.builtin.import_tasks",
        "import_role", "ansible.builtin.import_role",
        "import_playbook", "ansible.builtin.import_playbook",
    }

    @classmethod
    def _task_lines_in(cls, filepath: str, kind: str) -> list[int]:
        """Line numbers of every task Ansible can report as started.

        Uses the composed YAML node tree, whose mapping start lines are what
        task.get_path() reports, on every ansible-core version (AnsibleLoader
        and ansible_pos changed shape in 2.19). The old regex over '- name:'
        also caught named blocks (which never fire a task-start event), list
        items inside module arguments, and plays.
        """
        try:
            import yaml

            with open(filepath) as fh:
                root = yaml.compose(fh, Loader=yaml.SafeLoader)
        except Exception:  # noqa: BLE001 - unparsable or unreadable: not counted
            return []
        if not isinstance(root, yaml.SequenceNode):
            return []
        lines: list[int] = []
        if kind == "tasks":
            cls._walk_tasks(root, lines)
            return sorted(set(lines))
        for play in root.value:
            keys = cls._mapping(play)
            if keys is None or "hosts" not in keys:
                continue
            for section in cls._TASK_SECTIONS:
                if isinstance(keys.get(section), yaml.SequenceNode):
                    cls._walk_tasks(keys[section], lines)
        return sorted(set(lines))

    @staticmethod
    def _mapping(node) -> dict | None:
        import yaml

        if not isinstance(node, yaml.MappingNode):
            return None
        return {k.value: v for k, v in node.value if isinstance(k, yaml.ScalarNode)}

    @classmethod
    def _walk_tasks(cls, seq, lines: list[int]) -> None:
        import yaml

        for node in seq.value:
            keys = cls._mapping(node)
            if keys is None:
                continue
            if "block" in keys:
                for key in ("block", "rescue", "always"):
                    if isinstance(keys.get(key), yaml.SequenceNode):
                        cls._walk_tasks(keys[key], lines)
                continue
            if cls._STATIC_IMPORTS & set(keys):
                continue
            lines.append(node.start_mark.line + 1)

    # ------------------------------------------------------------------
    # Merge with prior run
    # ------------------------------------------------------------------

    def _load_existing_hits(self) -> dict[str, set[int]]:
        if not os.path.exists(self._output_path):
            return {}
        try:
            tree = ET.parse(self._output_path)
            root = tree.getroot()
            sources = root.findall(".//source")
            base = sources[0].text if sources else ""
            hits: dict[str, set[int]] = {}
            for cls in root.findall(".//class"):
                fname = cls.get("filename", "")
                fpath = os.path.abspath(os.path.join(base, fname)) if base else fname
                for line_el in cls.findall(".//line"):
                    if line_el.get("hits", "0") != "0":
                        hits.setdefault(fpath, set()).add(int(line_el.get("number")))
            return hits
        except Exception:  # noqa: BLE001
            return {}

    # ------------------------------------------------------------------
    # Cobertura XML writer
    # ------------------------------------------------------------------

    def _write_cobertura(self, all_tasks: dict[str, list[int]]) -> None:
        prior = self._load_existing_hits()
        merged: dict[str, set[int]] = {}
        for fpath in set(list(self._executed) + list(prior)):
            merged[fpath] = self._executed.get(fpath, set()) | prior.get(fpath, set())

        total = sum(len(v) for v in all_tasks.values())
        covered = 0
        for fpath, task_lines in all_tasks.items():
            covered += len(set(task_lines) & merged.get(fpath, set()))

        rate = (covered / total) if total else 0

        root_el = Element("coverage")
        root_el.set("version", "1")
        root_el.set("timestamp", str(int(time.time())))
        root_el.set("lines-valid", str(total))
        root_el.set("lines-covered", str(covered))
        root_el.set("line-rate", f"{rate:.4f}")
        root_el.set("branches-valid", "0")
        root_el.set("branches-covered", "0")
        root_el.set("branch-rate", "0")
        root_el.set("complexity", "0")

        sources_el = SubElement(root_el, "sources")
        src = SubElement(sources_el, "source")
        src.text = self._project_root

        packages_el = SubElement(root_el, "packages")
        pkg = SubElement(packages_el, "package")
        pkg.set("name", "ansible")
        pkg.set("line-rate", f"{rate:.4f}")
        pkg.set("branch-rate", "0")
        pkg.set("complexity", "0")

        classes_el = SubElement(pkg, "classes")

        for fpath in sorted(all_tasks):
            task_lines = all_tasks[fpath]
            executed = merged.get(fpath, set())
            rel = os.path.relpath(fpath, self._project_root)

            cls = SubElement(classes_el, "class")
            cls.set("name", os.path.basename(fpath))
            cls.set("filename", rel)
            hit = len(set(task_lines) & executed)
            cls.set("line-rate", f"{(hit / len(task_lines)) if task_lines else 0:.4f}")
            cls.set("branch-rate", "0")
            cls.set("complexity", "0")

            SubElement(cls, "methods")
            lines_el = SubElement(cls, "lines")
            for num in sorted(task_lines):
                line_el = SubElement(lines_el, "line")
                line_el.set("number", str(num))
                line_el.set("hits", "1" if num in executed else "0")

        tree = ElementTree(root_el)
        with open(self._output_path, "wb") as fh:
            tree.write(fh, encoding="utf-8", xml_declaration=True)
        self._display.display(
            f"Coverage report written to {self._output_path} "
            f"({covered}/{total} tasks covered)",
            color="green",
        )
