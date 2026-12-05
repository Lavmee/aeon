# What the phone can't do

What the phone can't do in a session open on the Mac (in the desktop app or a terminal), because
Claude Code or the desktop app doesn't let it, and what to look at before trying again.

## Starting a plan

The phone sends a plan back with what to change, but doesn't start it: only the plan's card on the
Mac leaves plan mode. A plan approved on the phone stays on that card, and the mod says so on the
Mac (`start_plan_here` in `plugin/hooks/register.tsx`). As of Claude Code 2.1.337 and the desktop
app 18.44023.0, both keep it to the person at the Mac:

- For a tool that needs the person (a question, a plan) Claude Code takes a hook's answer only if
  it refuses: an `allow` at `tool.check` or `PermissionRequest` doesn't dismiss the dialog, and the
  mod's own `$.tool.call` of `ExitPlanMode` raises the dialog too.
- The permission mode is the engine's own state (`{plugin: 'engine', key: 'mode'}`): a mod reads
  it and hears it change, but can't write it. Answering `ExitPlanMode` from `tool.call` with the
  tool's result would tell Claude the plan is approved while the session stays in `plan`, its
  edits held.
- The desktop's `set_session_permission_mode` ranks `plan` lowest (`plan` < `default` <
  `acceptEdits` < `auto` < `bypassPermissions`), and a session that raises its own mode waits for
  the person at the Mac to confirm it. None of the desktop's tools answers its plan card.

Claude's questions are another matter: answering one changes no mode, so the mod answers it from
`tool.call` with the tool's result, and the phone does it without the Mac.

In a session the daemon runs itself (open nowhere on the Mac) the phone does start the plan: the
daemon answers Claude's permissions, and the phone's answer carries the mode to go on in
(`setMode`).

Look again when the doc of `ToolCheckResult.decision` in the engine's types changes, or the
desktop's `ccd_session_mgmt` tools do.
