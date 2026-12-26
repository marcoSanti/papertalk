# Changelog

What each release changes, as the app's "What's new" screen shows it. Every pull request with a
user-visible change adds one line under `## Unreleased`, in this form:

`- <emoji> **Title**: one short sentence on what changed for the user.`

When `VERSION` is bumped to `X.Y.0`, rename `## Unreleased` to that version and start a new, empty
`## Unreleased` above it. Do that for a patch only to release it to everyone: a patch with a section
of its own is published as a stable release (see docs/development/releases.md). `app.sh` embeds only the build's own
section (or `Unreleased` when the version has none) into the app.

## Unreleased

## 0.10.0

- 🔗 **One server for text and voices**: Settings → Voices can use the LLM's server and API key, for servers like Cerea that have both kinds of models.
- 🔎 **Server error details**: when the LLM or speech server check fails in Settings, **Details** shows the request and the server's own reply.
- 🐛 **Speech through Cerea**: testing a speech server behind Cerea's gateway no longer fails when it lists the voices.

## 0.9.1

- 🐛 **Safer libraries**: fixes lost libraries and mind map connections, several crashes and a mail password left by Erase; a storage server now needs a token to be shared with other machines.

## 0.9.0

- 📬 **Suggested Papers**: a new sidebar section lists papers like yours from Semantic Scholar, ranked by your LLM; read each abstract in the details panel and import the ones you want.
- ✉️ **Google Scholar alerts**: Suggested Papers can also read your Google Scholar alert emails (Settings → Suggested Papers), as far back as you choose.

## 0.8.0

- 📽️ **Slide decks**: import a presentation as a PDF into its own Slides library; slides that are mostly pictures are described by your LLM.
- 🔗 **Link a deck to its paper**: a deck's Paper card links it to the paper it presents, and the paper lists its decks.
- 🐛 **Voicing crashes**: making audio for several papers in a row, or playing one while another is voiced, no longer runs the Mac out of memory.

## 0.7.0

- 🔎 **Ask cites the paper**: answers link each fact to its page, and the paper beside the chat jumps there with the quote highlighted.
- 📚 **Cited papers**: Details lists the papers a paper cites; open, copy or jump to each one in your library.
- 🎉 **What's new**: after an update, Papertalk opens once with a short list of what changed.
