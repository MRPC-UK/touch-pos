# Touch POS roadmap

## Done
- Version 1.3.0 built in an earlier claude.ai chat (selling page, customers, staff, wallet passes, receipts, two monitors, import and export, installer).
- 2026-11-26: imported into this project folder from the export file, libraries added, private GitHub repo made, icon recreated, installer build script added, features summarised in docs\features.md.

- 1.4.0: SQLite database for customers and all other data, customer import with automatic picture downloads, through a hidden helper.
- 1.4.1: customer import reads real member lists (first and last name, Photo URL, member numbers, sign-off dates, other separators and encodings).
- 1.5.0: batch selection in Historic products (restore selected, delete selected forever with one override code), alongside the existing batch delete on Stock and forecast.
- 1.6.0: continuous NFC reader with reader choice, tag IDs linked to customers and staff (in backups), tap to open on the selling page, restricted products for supervised customers with an override log, profiles on the second screen (several side by side), tech theme.
- 1.7.0: automatic backups after every change and full backups with pictures and customer folders, restore, per-customer folders with receipts, SMTP email of receipts and closure notices, UK bank holidays with open or closed decisions, staff tags (sign in, buy for themselves, price changes, override authorisation), A to Z customer picker with badges, customer display with items and full profile, tamper-evident audit log.
- 1.7.1: email status with Retry and Resend, Send from customer folders, Notify customers from a closed holiday, Change order amount (total or percentage), holiday check after rule changes, docs\how-it-works.md.
- 2.0.0: electronic payments only; QR codes, wallet passes and tag writing removed; pictures on the display only; one display window; JSON and CSV backups with pictures and folder import; data password and encryption; Resend or SMTP; scheduled closure emails with a queue; exact calendar rules with a preview; Charts for all staff; optional Xero.

## Next
- The owner's test run, then fix what comes up.
- Test email with Resend and a real mail server (port 465 implicit SSL is not supported; use 587 STARTTLS).
- Decide whether the installer should be an exe again, and update src\README.txt to match.
- Remove the duplicate autoBackup function and the old QR credential code that 2.0 replaced.
- Test Xero with a real organisation, and importing an encrypted backup on another computer.

## Later
- Features and fixes as the owner decides.
