# Keep awake while an agent is working

Renux can keep this computer from going to sleep while a coding agent is working. Turn on
**Settings > Server > Agents > Keep this computer awake while an agent is working**. It is off
by default.

## What counts as working

- A pane counts while its program tells Rex that it is working. Any program that reports its
  status this way counts, including agents Renux doesn't know by name. An agent's name or a
  progress bar alone is not enough.
- Every pane counts: background tabs, floating and minimized panes, and panes on the other
  hosts you are connected to.
- Agents that are blocked, done, failed or idle don't count. Neither do closed panes, or a host
  that is disconnected, until it connects again.

## When the computer can sleep again

As soon as no agent is working, you turn the setting off, or you close Renux.

## Limits

Renux asks the desktop not to suspend or go idle. The desktop can still suspend when you close
the lid, choose to suspend, or use one that doesn't support such requests. Logging out and
switching users are not held up.

If the desktop refuses, Renux asks again the next time an agent starts working, or when you
turn the setting off and on.
