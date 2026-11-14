# Security Policy

## Reporting a vulnerability

Please report security issues in RouterDesk privately by email to **security@hankee.com**. Do not open a public GitHub issue for a suspected vulnerability.

Include as much of the following as you can:

- The affected component, URL, or version
- Steps to reproduce, or a proof of concept
- The impact you observed or expect
- Whether you want to be credited, and under what name

Reports in English or Chinese are welcome.

## What to expect

RouterDesk is maintained by one person. I aim to acknowledge a report within 7 days, keep you updated while I investigate, and tell you when a fix ships. Please give me a reasonable time to fix an issue before you disclose it publicly.

## Scope

In scope: the RouterDesk installer, scripts, and web UI in this repository. Vulnerabilities in RustDesk itself, ASUSWRT-Merlin firmware, or Entware packages should go to those projects; tell me if RouterDesk makes one of them exploitable.

## Supported versions

Only the latest commit on `main` receives security fixes.

## Testing guidelines

- Test only against accounts and data you own.
- Do not access, change, or delete other users' data.
- Do not run denial-of-service tests, spam, or social engineering against users or the maintainer.
