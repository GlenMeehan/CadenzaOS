# Security Policy

CadenzaOS is an early research project: a hobby 64-bit x86-64 operating system.
Please read the status section of the README before relying on it.

## Supported versions

Only the latest release and the `dev` branch are supported. Fixes are made on
`dev` and shipped in the next release; older releases are not patched.

| Version | Supported |
|---|---|
| 0.9.x (latest) | ✅ |
| `dev` branch | ✅ |
| 0.6.x and earlier | ❌ |

## Known limitations (not vulnerabilities)

Memory protection is partial. A program chooses ring 3 with a flag in its own
header; without the flag it runs in ring 0 and can read and overwrite kernel
memory. A hostile program can simply leave the flag off, so CadenzaOS should
not be used to run untrusted programs. SSE registers are also not saved on
interrupts or task switches.

A report that only demonstrates these limitations is not treated as a
vulnerability. A way for a ring 3 program to read or change memory it does not
own, or to crash the kernel, is in scope.

## What is in scope

- Kernel code that handles untrusted input: syscall arguments (for example,
  pointer & length validation, and file & drawing syscalls), the program header (`CDZP`) and bundle
  (`CDZB`) parsers, and the CodaFS on-disk structures.
- The build scripts and GitHub Actions workflows.

## Reporting a vulnerability

Please report privately, not in a public issue or pull request: open the
**Security and quality** tab of this repository, go to **Advisories**, and
choose **Report a vulnerability**.

You need a GitHub account to use this button. If you do not have one, open a public issue titled "Security contact request" with no details, and I will arrange a private channel.

Include the version or commit, how you ran it (QEMU or real hardware), the
steps to reproduce, and what you think the impact is.

## What to expect

CadenzaOS is maintained by one person. You can expect an acknowledgement within
7 days, and an update when there is something to report. I will tell you whether
the report is accepted or declined and why. Accepted reports are fixed on `dev`
first, and reporters are credited in the release notes unless they prefer not to
be.
