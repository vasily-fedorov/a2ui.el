# Manual QA

Behaviour that batch ERT cannot exercise. Run each step in an interactive
Emacs against a live server (or a replayed file where the item says so);
tick the box only when the observed result matches the expected one.
Every expectation below was read from the current source, and the places
where the code differs from the obvious guess carry a note and a
file:line.

## How to get a live surface

Stand A is the scripted A2A agent from `docs/testing.md`: no API key, a
recorded scenario, deterministic. From this repository's root:

```sh
git clone --depth 1 https://github.com/a2ui-project/a2ui.git /tmp/a2ui-upstream
cd /tmp/a2ui-upstream && uv sync --package a2ui-e2e-agent
```

The one-shot check, also from `docs/testing.md`, proves the stand is
healthy and exits on its own:

```sh
A2UI_UPSTREAM=/tmp/a2ui-upstream ./test/e2e/run-a2a-stand.sh
```

For the checks below, run the same agent by hand (this is the command
the script starts) and connect from Emacs:

```sh
cd /tmp/a2ui-upstream
NO_PROXY=localhost,127.0.0.1 no_proxy=localhost,127.0.0.1 \
  .venv/bin/python -m a2ui_e2e_agent --port 10010 --format direct_json
```

```elisp
(require 'a2ui)
(a2ui-connect-a2a "http://localhost:10010")
```

Start Emacs with the same `NO_PROXY` setting if your environment uses a
proxy; otherwise the agent-card request can go through it. The scenario
is `conformance/e2e/login_form_action.yaml`: an Email `TextField`, a
Password `TextField` with `variant: obscured`, and a `Sign In` button.
To get it, press `C-c C-c` and send:

```
Show a login form with an email field, a password field, and a "Sign In" button.
```

Stand B is the MCP recipe sample, used by check 4 (its `ChoicePicker`
widgets are the only fixed-selection widgets in the stands):

```sh
cd /tmp/a2ui-upstream && uv sync --package a2ui-mcp-recipe-demo
```

```elisp
(require 'a2ui)
(a2ui-connect-mcp "uv run --directory /tmp/a2ui-upstream/samples/community/mcp/a2ui-over-mcp-recipe --with mcp<2 python -m server --transport stdio")
```

Do not quote `mcp<2`: `a2ui-connect-mcp` splits the string into argv
without a shell, so quotes become part of the package spec.

Check 12 uses a replayed file from the same checkout:

```elisp
(a2ui-render-file "/tmp/a2ui-upstream/specification/v0_8/json/catalogs/basic/examples/music-player.json")
```

## 1. Typing into a field

- **Do:** On the login surface, put point in the `Email` field, type
  `ada@example.com`, press `RET`, then press `C-c C-d`.
- **Expect:** The characters appear in the field. `C-c C-d` opens
  `*a2ui-data:login*` with the email set to `ada@example.com`. `RET`
  moves point to the next widget (the Password control) and does not
  change the data.
- **Observed:** [ ]
- **If it fails:** Paste the data buffer and the echo-area message. Note
  that `RET` inside a field is Emacs' `widget-field-activate`, not this
  mode's `a2ui--activate`.
- **Note:** This differs from intuition: `RET` is not the commit. The
  `TextField` `:notify` writes the bound path on every change
  (`a2ui-widgets.el:574-576`), so the value is already in the model
  before `RET`.

## 2. TAB and S-TAB order

- **Do:** With point at the start of the login buffer, press `TAB` four
  times, then `S-TAB` once from the start again.
- **Expect:** `TAB` visits the Email field, the Password control, the
  Sign In button, then wraps to the Email field. `S-TAB` from the start
  wraps backwards to the Sign In button.
- **Observed:** [ ]
- **If it fails:** Paste the symbol at point after each press
  (`M-: (widget-type (widget-at (point)))`) and the echo-area message.
- **Note:** Both directions are in `a2ui-mode-map`
  (`a2ui-render.el:73-75`). Inside the field, `TAB` is also bound to
  `widget-forward` by the field's own keymap, so it still advances.

## 3. Mouse click on a button

- **Do:** On the live login surface type `ada@example.com`, then click
  the `Sign In` button with the mouse (or put point on it and press
  `RET`).
- **Expect:** The client sends the `sign_in` action and the scripted
  agent replaces the form with the signed-in confirmation (`Welcome
  back!`, `Signed in as ada@example.com.`). The click reaches
  `a2ui-dispatch-action` through the push-button's action
  (`a2ui-widgets.el:530-543`), and the envelope goes to the connection
  (`a2ui-core.el:1053-1061`).
- **Observed:** [ ]
- **If it fails:** Paste the buffer text and `C-c C-l`. A message
  `This surface is read-only` means the buffer came from
  `a2ui-render-file` (`a2ui.el:94-95`), not from the live stand; the
  click itself did reach the dispatch.

## 4. ChoicePicker in menu form

- **Do:** Connect to stand B. On the `recipe-form` surface put point on
  `Cooking style` and press `RET` (or click it). A temporary window
  lists `0 = Grilled`, `1 = Baked`, `2 = Slow-Cooked`; press `1`. Then
  press `C-c C-d`.
- **Expect:** The line becomes `Cooking style: Baked` and the data model
  holds `cookingStyle` = `Baked`. A `ChoicePicker` with
  `maxAllowedSelections` of at most 1 renders as `menu-choice`
  (`a2ui-widgets.el:639-701`); the selection is one digit read by
  `read-char-choice`, not a completing-read prompt.
- **Observed:** [ ]
- **If it fails:** Paste the data buffer and the contents of the
  temporary choice window.
- **Note:** This differs from intuition: before you choose, the menu can
  show `Grilled` although the model has no `cookingStyle` entry. A value
  that is not among the options falls back to the first option for
  display only (`a2ui-widgets.el:675-685`).

## 5. Window resize

- **Do:** On the login surface note the width of the Card's top border,
  shrink the frame (drag its edge, or in a GUI use
  `M-: (set-frame-width (selected-frame) 60)`), then press `g`.
- **Expect:** No error and no horizontal scrolling: `truncate-lines` is
  nil and `visual-line-mode` is on (`a2ui-render.el:88-91`). The border
  drawn before the resize keeps its old width and wraps at the window
  edge. After `g` the border is redrawn to fit, because its width comes
  from `window-body-width` at render time
  (`a2ui-widgets.el:134-145`).
- **Observed:** [ ]
- **If it fails:** Paste `M-: (window-body-width)` and the first two
  buffer lines.
- **Note:** This differs from intuition: resizing does not trigger a
  redraw (nothing watches window size), so an unrefreshed surface looks
  broken at the new width until `g`.

## 6. Focus survives a patch

- **Do:** On stand A, type into `Email` and leave point inside the field.
  With the a2ui buffer current, run `M-:` with:

  ```elisp
  (let ((surface (a2ui--surface-at-point)))
    (a2ui-set-data-value "/email" "patched@example.com" surface)
    (a2ui--apply-result-now (list :surface surface :data-changed t
                                  :paths '("/email"))))
  ```

- **Expect:** The field shows `patched@example.com` and point is still
  inside it, at the same character offset. The result path saves
  `(ID . OFFSET)` before patching and restores it afterwards
  (`a2ui-render.el:431-444`, `a2ui-render.el:525-544`).
- **Observed:** [ ]
- **If it fails:** Paste `M-: (point)` before and after, plus
  `M-: (a2ui--inside-field-p)` after.
- **Note:** No stand turn patches a field in place (the login reply
  replaces the whole form), so the injection is the only way to run this
  check. It applies the same result object a server update produces.

## 7. The inspection commands

- **Do:** On the login surface run `C-c C-d`, `C-c C-v`, and `C-c C-l`.
  Then open a fresh buffer, run `M-x a2ui-mode`, and run the same three
  keys plus `C-c C-c` and `C-c C-k`.
- **Expect:** With a connection, `C-c C-d` opens `*a2ui-data:login*` in
  emacs-lisp-mode with the model alist, `C-c C-v` opens
  `*a2ui-json:login*` in js-mode with a JSON array of the raw
  components, and `C-c C-l` opens `*a2ui-log:login*` in special-mode.
  Without a connection all five commands signal
  `No A2UI connection in this buffer` (`a2ui.el:106-109`).
- **Observed:** [ ]
- **If it fails:** Paste each buffer's mode line and first lines, and
  the echo-area message for the no-connection case.
- **Note:** This differs from intuition: on a clean A2A run the log
  buffer is empty. The A2A log records only stderr and errors
  (`a2ui-transport-a2a.el:475`, `a2ui-core.el:556`); the file transport
  records each replayed envelope (`a2ui.el:71-75`), so
  `a2ui-render-file` does show content there.

## 8. Disconnect

- **Do:** On stand A run `C-c C-k`, then evaluate

  ```elisp
  (list (a2ui--connection-state a2ui--current-connection)
        (process-live-p
         (plist-get (a2ui--connection-options a2ui--current-connection)
                    :process)))
  ```

  Then press `C-c C-c` and send `hello`.
- **Expect:** The echo area says `Disconnected login`, the evaluation
  returns `(closed nil)`, and the send does not error. The send starts a
  new request, so the state becomes `busy` and later `ready`.
- **Observed:** [ ]
- **If it fails:** Paste the evaluation result, the echo area, and
  `C-c C-l`.
- **Note:** This differs from intuition: for A2A the disconnect is not
  final. `a2ui-a2a-send-text` has no closed guard and the process start
  sets `busy` unconditionally (`a2ui-transport-a2a.el:540`), while the
  finish restores `ready` unless the state is still `closed`
  (`a2ui-transport-a2a.el:525-526`).

## 9. Typing outside a field

- **Do:** On the login surface put point on the surface header or a Card
  border and type `x`, then try `SPC`.
- **Expect:** The echo area shows
  `A2UI buffer is read-only outside input fields` and no character is
  inserted. `self-insert-command` is remapped to `a2ui--no-edit`
  (`a2ui-render.el:79`, `a2ui-render.el:98-103`); the same command still
  inserts inside a field.
- **Observed:** [ ]
- **If it fails:** Paste the buffer text around point and the echo-area
  message.

## 10. Obscured field

- **Do:** On the login surface put point on the Password control and
  press `RET` (or click it). Enter `secret` at the `New value: ` prompt.
  Watch the buffer, then press `C-c C-d`, then press `g`.
- **Expect:** Nothing appears in the buffer while you type at the
  prompt. The bullets stay at their old count right after entry, because
  `a2ui--write-path` skips the node being edited
  (`a2ui-widgets.el:504-522`). `C-c C-d` already shows the new password
  value. After `g` the control is redrawn with one bullet per character
  (six for `secret`), from `a2ui-widgets.el:558-565`.
- **Observed:** [ ]
- **If it fails:** Paste the line before and after, and the data buffer.
- **Note:** The obscured field is a push-button, not an editable field,
  and the value is stored in clear in the data model; only the display
  is hidden.

## 11. Refresh with g

- **Do:** On stand A type `abc` into Email, then press `g`.
- **Expect:** The buffer is redrawn with one surface header and one Email
  field, the field still shows `abc` (the model was written while
  typing), and point is at the end of the buffer, not back in the field.
  `a2ui-refresh` redraws through `a2ui-render-connection`, which erases
  the buffer (`a2ui-render.el:347-351`,
  `a2ui-render.el:328-344`).
- **Observed:** [ ]
- **If it fails:** Paste the buffer text and `M-: (point)`.
- **Note:** This differs from intuition: a refresh is not
  focus-preserving; go back to the field with `TAB` or a click.

## 12. Slider buttons

- **Do:** Render the `music-player.json` file from the preamble, put
  point on the plus button and press `RET`, then put point on the minus
  button and press `RET` twice. Run `C-c C-d` after each step.
- **Expect:** The readout `0.45/1` becomes `1/1` (the step defaults to 1
  and the value is clamped to `maxValue`), the readout repaints in
  place, and the model holds `1`. Two minus presses leave the readout at
  `0/1` and the model at `0`. The actions are local, so they work on the
  read-only file surface (`a2ui-widgets.el:712-759`).
- **Observed:** [ ]
- **If it fails:** Paste the readout line and the data buffer after each
  press.
