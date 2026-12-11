# mu4e-avatars

Show a sender avatar in the [mu4e](https://www.djcbsoftware.nl/code/mu/mu4e/)
message view (inline in the `From:` line) and in the `From` column of the
headers list.

[![CI](https://github.com/eval-exec/mu4e-avatars/actions/workflows/ci.yml/badge.svg)](https://github.com/eval-exec/mu4e-avatars/actions/workflows/ci.yml)

![version](https://img.shields.io/badge/version-0.6.5-blue)
![license](https://img.shields.io/badge/license-GPL--3.0--or--later-blueviolet)

![mu4e-avatars in the mu4e headers list](https://github.com/user-attachments/assets/1331a9d2-1505-4654-9d17-1600e3cbb428)

*Sender avatars in the mu4e headers list (personal rows blurred; the image is
hosted on [issue #1](https://github.com/eval-exec/mu4e-avatars/issues/1) rather
than committed).*

## How it works

Avatars are resolved by an ordered chain of **providers**, stopping at the
first one that yields an image:

| Provider   | Source                                        | Network | Notes |
|------------|-----------------------------------------------|---------|-------|
| `local`    | `mu4e-avatars-local-avatars`                  | no      | Exact address or regexp → image file |
| `github`   | `avatars.githubusercontent.com/<login>`       | yes     | The **actor** of a GitHub notification, from `X-GitHub-Sender` (instead of every mail showing the GitHub logo); app bots such as `cubic-dev-ai[bot]` included |
| `gravatar` | `gravatar.com/avatar/<md5(email)>?d=404`      | yes     | Only for people who registered at gravatar.com |
| `favicon`  | `www.google.com/s2/favicons?domain=<domain>`  | yes     | Gives companies/newsletters a real logo; sending subdomains (`send.example.com`) fall back to the parent domain |
| `initials` | generated locally (coloured SVG monogram)     | no      | Always succeeds; used as the instant placeholder |

The chain is asynchronous and non-blocking:

1. The view renders immediately with generated initials.
2. If no cached image exists, vendors are queried in the background with
   `url-retrieve`.
3. When an image arrives it replaces the placeholder and is cached under
   `mu4e-avatars-cache-dir` (one file per sender).
4. "No avatar found" is negatively cached for `mu4e-avatars-negative-cache-ttl`.

Nothing on the UI path waits for the network, so scrolling or opening a
message is never slowed down by a lookup.

The cache is persistent: successful avatars are **content-addressed** files
(`<key>-<content-hash>.<ext>`) referenced by a `<key>.path` pointer, and
negative results are `<key>.missing` markers with their expiry.  A cache path
therefore never changes content — important on Emacsen that cache decoded
images by file name.  Legacy `<key>.png` files are migrated on first use.
After an Emacs restart nothing is fetched again until a marker expires; a
cached avatar is read from disk with no network traffic.

By default (`mu4e-avatars-fetcher 'auto`) requests run through a **curl child
process**: DNS resolution, TLS and HTTP all happen outside Emacs, so not even
hostname lookup can block the main thread.  If curl is unavailable it falls
back to `url-retrieve`, which is asynchronous too but resolves hostnames
in-process (a normal `getaddrinfo` call that can block briefly).

In the **message view** the avatar is placed inline in the `From:` line, and
the network chain runs as described above.  In the **headers list**
(`mu4e-avatars-headers-mode`) the image is prepended to the `From` column of
each row using only local/cached images and generated initials — a list with
hundreds of senders never triggers network requests.  Open a message once to
populate the cache for its sender.

Both modes size the avatar to the current **line height** by default
(`mu4e-avatars-size` / `mu4e-avatars-headers-size` set to `auto`), so rows do
not become taller.

### GitHub notifications

Every GitHub notification is sent from `notifications@github.com`, so a
From-based lookup would show the same GitHub logo for every commenter.  GitHub
adds the actor's login in the **`X-GitHub-Sender`** header (documented in
GitHub's "Email notification headers" reference), so the `github` provider
fetches `https://avatars.githubusercontent.com/<login>` and keys the cache by
username.  **App bots** (logins ending in `[bot]`) need one extra step: their
login-constructed avatar URL can point at the wrong image, so the provider
first calls `GET https://api.github.com/users/<logincode>` and uses the
canonical `avatar_url` (an `avatars.githubusercontent.com/in/<id>` URL), with
the direct URL as fallback.  Unauthenticated API requests are limited to
60/hour, but the resulting avatar is cached, so each bot is looked up at most
once.  The GitHub logo is only a fallback if the lookup fails.

The headers list learns actors without blocking: one batch child process
(`grep`) reads `X-GitHub-Sender` for every visible GitHub row and maps each
message-id to its actor.  With `mu4e-avatars-headers-prefetch` enabled
(default), every visible sender then resolves through the normal provider
chain — at most `mu4e-avatars-prefetch-concurrency` identities at a time
(default **2**) — and rows update as images arrive.  The email-keyed cache is
ignored for GitHub notifications without a known actor (it could only be the
generic GitHub favicon), so those rows show display-name initials until the
actor is known.

## Architecture

Three files with explicit layer boundaries:

- `mu4e-avatars-core.el` — the `mu4e-avatars-identity` struct, the cache
  state machine, the provider protocol and registry, fetchers, and
  `mu4e-avatars-resolve`. No mu4e dependency; usable from other mail clients.
- `mu4e-avatars-mu4e.el` — view and headers adapters. The only code that
  knows about mu4e messages, `X-GitHub-Sender`, and the message-id index.
- `mu4e-avatars.el` — facade (`require` both, `provide` the package).

Extension points:

- **Providers.** A provider is a function called as `(IDENTITY DONE)`; it must
  call `DONE` exactly once with an image or nil. Register one with:

  ```elisp
  (mu4e-avatars-register-provider 'contacts
    (lambda (identity done)
      (funcall done (my-contact-photo (mu4e-avatars-identity-email identity)))))
  (setq mu4e-avatars-providers '(contacts github gravatar favicon initials))
  ```

  The chain runner isolates provider errors, skips unknown providers, and
  protects against a provider calling `DONE` twice.
- **Fetchers.** `mu4e-avatars-fetcher` may be a function `(URL KEY CALLBACK)`;
  the two built-ins (`curl` child process, `url-retrieve`) implement the same
  contract.

Public API:

- `(mu4e-avatars-resolve IDENTITY &optional CALLBACK)` — cache-aware,
  asynchronous resolution; returns a cached image or schedules a lookup.
- `(mu4e-avatars-get EMAIL &optional CALLBACK)` — convenience wrapper.
- `(mu4e-avatars-identity-create EMAIL &optional NAME GITHUB)`.
- `(mu4e-avatars-register-provider SYMBOL FUNCTION)`.
- `(mu4e-avatars-prefetch IDENTITIES &optional CALLBACK)` and
  `(mu4e-avatars-cancel-prefetch)`.
- `mu4e-avatars-clear-cache`.

## Requirements

- Emacs 29.1 or newer with SVG support (`(image-type-available-p 'svg)`)
- mu4e 1.8 or newer (the message view is used through `mu4e-view-rendered-hook`;
  the headers mode advises `mu4e~headers-field-value`)
- `curl` is recommended: it keeps DNS/HTTP off the Emacs main thread
  (`mu4e-avatars-fetcher`)
- `grep` for the headers actor scan (any POSIX system)

The favicon provider deliberately uses Google's favicon service because it
returns PNG.  Emacs without ImageMagick cannot display `.ico` files, which is
what many other favicon services return.

## Installation

Not on MELPA yet; install straight from GitHub.

### `package-vc` (Emacs 29+)

```elisp
(package-vc-install "https://github.com/eval-exec/mu4e-avatars")
```

### straight.el

```elisp
(use-package mu4e-avatars
  :straight (:host github :repo "eval-exec/mu4e-avatars")
  :after mu4e
  :config
  (mu4e-avatars-mode 1)          ; message view
  (mu4e-avatars-headers-mode 1)) ; headers list (optional)
```

### Manual

Clone into a directory on `load-path`:

```sh
git clone https://github.com/eval-exec/mu4e-avatars ~/.emacs.d/lisp/mu4e-avatars
```

```elisp
(add-to-list 'load-path "~/.emacs.d/lisp/mu4e-avatars")
(require 'mu4e-avatars)
(with-eval-after-load 'mu4e
  (mu4e-avatars-mode 1)
  (mu4e-avatars-headers-mode 1))
```

## Configuration

Everything is optional; the defaults work out of the box.

```elisp
(use-package mu4e-avatars
  :after mu4e
  :config
  (mu4e-avatars-mode 1)
  (mu4e-avatars-headers-mode 1)

  ;; Size in pixels, or `auto' to match the line height (default).
  (setq mu4e-avatars-size 'auto
        mu4e-avatars-headers-size 'auto)

  ;; Keep DNS and HTTP outside the Emacs process (recommended).
  (setq mu4e-avatars-fetcher 'curl)

  ;; Prefetch avatars for visible senders, at most 2 at a time.
  (setq mu4e-avatars-headers-prefetch t)
  (setq mu4e-avatars-prefetch-concurrency 2)

  ;; Try GitHub actor, Gravatar, the domain's favicon, then initials.
  ;; Drop the network providers to stay fully offline.
  (setq mu4e-avatars-providers '(local github gravatar favicon initials))

  ;; Hand-picked images win over everything else.
  (setq mu4e-avatars-local-avatars
        '(("boss@example.com"       . "~/pictures/boss.png")
          ("@company\\.example$"    . "~/pictures/company.png")))

  ;; Where downloaded images are remembered.
  (setq mu4e-avatars-cache-dir
        (expand-file-name "mu4e-avatars/" user-cache-directory)))
```

Commands and functions:

- `M-x mu4e-avatars-mode` — toggle the view integration
- `M-x mu4e-avatars-headers-mode` — toggle avatars in the headers list
- `M-x mu4e-avatars-clear-cache` — delete every cached image and negative marker
- `(mu4e-avatars-resolve IDENTITY &optional CALLBACK)` — identity-based resolution
- `(mu4e-avatars-get EMAIL &optional CALLBACK)` — resolve an avatar by address
- `(mu4e-avatars-prefetch IDENTITIES &optional CALLBACK)` — queue background
  resolutions at `mu4e-avatars-prefetch-concurrency`; a callback runs per identity
- `(mu4e-avatars-cancel-prefetch)` — drop queued prefetches (in-flight ones finish)

## Privacy

The `local` and `initials` providers never touch the network.  The two
network providers do:

- **Gravatar** receives `MD5(lowercase(email))`.  Common addresses can be
  reversed with precomputed tables, so this is effectively a hashed address
  lookup.  It is worth knowing that this leaks which senders you receive
  mail from, to gravatar.com.
- **Favicon** sends only the **domain** part of the address (e.g.
  `example.com`), not the local part.
- **GitHub** sends the actor login (from `X-GitHub-Sender`) to
  `avatars.githubusercontent.com`.

**Prefetching matters for privacy:** with `mu4e-avatars-headers-prefetch`
enabled (the default), merely rendering a headers list resolves avatars for
*every visible sender*, which can mean many lookups.  Set it to nil to only
use local and already-cached images in the list; opening a message then
resolves that one sender.

To disable all external requests:

```elisp
(setq mu4e-avatars-providers '(local initials))
```

## Why not Gmail/Google profile photos?

Gmail profile pictures are not part of the email and there is no
address-keyed public endpoint for them.  The Gmail web client fetches them
with the signed-in user's session via Google's People lookup; a mail client
has no equivalent access.  GitHub avatars are only possible when you know the
GitHub *username*, and mapping an arbitrary sender address to a username is
unreliable — so this package sticks to Gravatar, domain favicons and
initials, the same fallback chain used by Thunderbird's avatar add-ons.

## Performance notes

- The synchronous work per message is: read the `From` field, MD5 the
  address, and hash-table/cache-file lookups.  That is microseconds.
- Network lookups are asynchronous; a cold lookup costs one DNS/TLS request
  per provider in the chain (plus one per extra favicon candidate domain).
  With a warm cache there are zero requests.
- With the curl fetcher, DNS resolution is in the child process too.  The
  only work left on the main thread is a small file rename and image scaling.
- Remote images are requested at no less than 64 px and downscaled to the
  line height, so favicons stay sharp.
- 4xx responses are rejected by inspecting the HTTP status line, because some
  Emacs builds do not surface them through `url-retrieve`.
- Generated initials are SVG images produced by Emacs itself, so the
  placeholder appears instantly.
- Requested images are twice the display size for sharpness on HiDPI
  screens and are scaled once by Emacs when loaded.
- The headers actor scan is a single child process, not one per row.
- Prefetching is throttled by `mu4e-avatars-prefetch-concurrency` (default 2)
  and shared across scans.
- Both positive (image files) and negative (`<key>.missing` markers)
  results persist across restarts, so a sender is not fetched twice.
- `auto` sizing uses the line height, so an avatar never increases row
  height in the view or the headers list.
- The headers list draws only from local files, the disk cache and generated
  initials; it never queues one HTTP request per row.

A Rust/WebAssembly accelerator would not help: the expensive part is the
network round-trip, not hashing or image decoding.

Emacs still has no asynchronous DNS: `url-retrieve` resolves hostnames with
a blocking `getaddrinfo` on the main thread.  That is why the default fetcher
shells out to curl — the same architecture used by `plz.el`, the GNU ELPA
HTTP library.

## Limitations

- Images only appear in graphical frames; terminal frames show no avatar.
- Gravatar coverage is low outside developer circles — most senders fall
  through to a domain favicon or initials.
- The headers mode advises the internal `mu4e~headers-field-value`, so a
  future mu4e refactor could require an update.  The view integration uses
  the public `mu4e-view-rendered-hook`.
- GitHub actor avatars (from `X-GitHub-Sender`) are resolved in the message
  view only; the headers list shows display-name initials for those rows.
- Resolution reads a bounded prefix of the message file to obtain
  `X-GitHub-Sender`.  This is local I/O in the view hook (not network) — a few
  kilobytes read; everything else is asynchronous.
- The view integration assumes a header block at the top of the buffer, with
  a `From:` line, which is how mu4e renders messages.

## Development

```sh
make compile   # byte-compile
make test      # run the ERT suite
```

CI runs both on Emacs 29.4 and 30.1.

## License

GPL-3.0-or-later.  See [LICENSE](LICENSE).
