# Differences from the HD DVD specification

Where discs were authored against players that behave differently from the specification, the library follows
the discs:

- `Chapter.number`, and the chapter event's `oldValue`/`newValue`, count from 0 (the chapter's index in
  `Title.chapters`). The spec numbers chapters from 1.
- An application's scripts run as one program, in manifest order, rather than as separate scripts: a script may
  use a variable that a later one declares.
- An explicit `navUp`/`navDown`/… of `none` blocks that direction; the spec treats `none` like an unset value.
- `getProperty("backgroundImage")` returns absolute URIs, not the URI as written.
- `changeLayout`'s crop rectangle applies to the scaled video.
- A `fontSize` is the height of the font's ascent and descent (hhea), not its em ([XSL] 7.8.4): only then do
  discs' labels fit beside their values and their dialogs' lines in their boxes.
- Scripts may use `arguments` and `caller` on functions, which older script engines provided.
- Playlists and markup are parsed leniently (for example integers where the spec has booleans).
- Boolean arguments of DOM methods (`useCapture`, `deep`…) default to false when missing; the spec's argument
  rules would throw.
- `document.createElement` on a page creates an element in the page's namespace, so it is laid out.
- A scheduled event exactly at the time a jump or a title starts from does not fire (discs resume at the time an
  event fired and would get it again); one at 00:00:00:00 fires when a title starts from its beginning.
- A title's first track events go only to the applications running before the title began.
- An `application_end` sent because the title ended or a jump left it cannot be cancelled: the title has already
  changed.
- `dispatchEvent` always returns true: events reach each application later, as queued work items.
