## What and why

<!-- One or two sentences. Link the ticket. -->

## Checks

- [ ] No real site data (hostnames, IP plans, keys, scan results); only `*.example` configs
- [ ] Scripts changed: ShellCheck passes locally (`shellcheck -x -S warning <file>`)

## Tailoring changes (only if `tailoring/` changed)

<!-- See tailoring/README.md. One deviation per commit. -->

- [ ] Each changed deviation has `reason`, `compensation`, `ticket`, `approved_by`, `since`, `review_by`
- [ ] Each commit has the subject `tailoring(<role|host>): ...` and the trailers `Rule:` or `Variable:` and `Ticket:`
- [ ] `python3 tailoring/tailor.py check --ds-dir <content>` passes
- [ ] `python3 tailoring/tailor.py report` run and the reports committed
- [ ] Scan evidence for a new or revoked deviation (host, date, result) is in the commit body or ticket
- [ ] Reviewer is not the person who approved the deviation
