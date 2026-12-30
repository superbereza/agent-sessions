"""lib/tmux_guard.py on REAL screens (tests/fixtures/tmux: Claude Code 2.1.358, Codex 0.180.0).
Run: python3 tests/test_tmux_guard.py"""
import pathlib, sys, unittest
ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))
import tmux_guard as g  # noqa: E402

FX = ROOT / "tests" / "fixtures" / "tmux"
MENU = ["  Pick one", "› First", "  Second", "  ↑↓ choose · enter select · esc dismiss"]


def state(name, agent, y, visible=True, command="", in_mode=False, screen=None):
    screen = (FX / f"{name}.ansi").read_text() if screen is None else screen
    return g.classify(screen, agent, y, visible, command or agent, in_mode)[0]


class Guard(unittest.TestCase):
    def test_empty_input_is_ready(self):
        self.assertEqual(state("claude-idle", "claude", 42), "ready")      # dim placeholder is not a draft
        self.assertEqual(state("codex-idle", "codex", 41), "ready")

    def test_busy_agent_is_ready(self):                                    # the message just queues
        self.assertEqual(state("claude-busy", "claude", 42), "ready")
        self.assertEqual(state("codex-busy", "codex", 41), "ready")

    def test_draft(self):
        self.assertEqual(state("claude-draft", "claude", 42), "draft")
        self.assertEqual(state("codex-draft", "codex", 41), "draft")
        self.assertEqual(state("claude-draft-multiline", "claude", 42), "draft")

    def test_permission_dialog(self):
        self.assertEqual(state("claude-permission", "claude", 39, False), "blocked")
        self.assertEqual(state("codex-permission", "codex", 43, False), "blocked")

    def test_menu_above_a_normal_input_line(self):
        self.assertEqual(state("claude-menu-over-composer", "claude", 36, False), "blocked")
        # the hint alone is enough, even with the cursor in the input line
        self.assertEqual(state("claude-menu-over-composer", "claude", 42, True), "blocked")
        lines = (FX / "codex-idle.ansi").read_text().split("\n")
        top = max(i for i, l in enumerate(lines[:41]) if "────" in l)
        screen = "\n".join(lines[:top] + MENU + lines[top:])
        self.assertEqual(state("", "codex", 41 + len(MENU), screen=screen), "blocked")

    def test_banner_that_typing_dismisses(self):
        self.assertEqual(state("codex-recap-banner", "codex", 41), "ready")

    def test_shell_mode_would_run_the_message(self):
        self.assertEqual(state("claude-bash-mode", "claude", 42), "blocked")

    def test_agent_gone(self):
        self.assertEqual(state("exited-shell", "claude", 5, command="zsh"), "gone")
        # the old screen may still be visible above the shell prompt
        self.assertEqual(state("claude-idle", "claude", 42, command="-bash"), "gone")

    def test_scroll_mode_and_unknown_screen(self):
        self.assertEqual(state("claude-idle", "claude", 42, in_mode=True), "blocked")
        self.assertEqual(state("", "claude", 0, screen="hello\n"), "blocked")

    def test_other_agents_cannot_be_checked(self):
        self.assertEqual(state("", "goose", 0, screen="> \n"), "unknown")
        self.assertEqual(state("", "goose", 0, command="zsh", screen="$ \n"), "gone")


if __name__ == "__main__":
    unittest.main()
