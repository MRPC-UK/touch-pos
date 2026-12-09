# How Touch POS works (version 2.0.0)

This explains how each part of the upgrade works in this program, as the upgrade draft asked.

## The two parts
- The app is one web page (src\app\index.html) shown in its own Microsoft Edge window. It runs offline.
- A hidden PowerShell helper (src\touchpos-helper.ps1) runs beside it on this computer only (address 127.0.0.1, port 47615). It keeps the SQLite database, reads the NFC reader, writes files, sends email and keeps the audit log. Every request needs a secret key made at install time (helper.key), so other programs and web pages cannot use it.
- The page talks to the helper through src\app\lib\db-store.js (posStore).

## Continuous NFC
- The helper watches PC/SC readers (for example ACR122U) through Windows smart card services (winscard) on its own thread, so the reader is always listening with nothing to press.
- The page asks the helper for new taps all the time (long polling on /nfc). Repeat taps of the same tag within 1.5 seconds are ignored. If the reader is unplugged the helper keeps trying and reconnects by itself.
- Readers that type like a keyboard also work.
- Tag IDs are stored in capitals with no separators, for example 04A1B2C3. One tag can belong to one person; moving it asks first.

## Who a tag belongs to
- Customer tag: opens that customer on the selling page and on the customer display.
- Staff tag: signs in when the till is locked or empty. While a dialog is asking for authorisation, it authorises the override. Tapping your own tag while signed in adds your linked customer profile so you can buy for yourself. Someone else's tag during an order asks whether to add them as a customer or switch user.
- Unknown tag: asks whether to link it to a customer, a staff member (administrators) or a new customer.

## Staff buying for themselves and price changes
- In Staff and credentials, a staff member is linked to a customer profile.
- Staff can change prices only on lines for their own linked profile. Administrators can change any price.
- Tap the quantity on a line and choose Change price, or use Change order amount for a new total or a percentage discount.
- Each sale line keeps the normal price (orig), the price charged, who changed it (ovBy) and the reason (ovWhy). Receipts and emails show both prices.

## Restricted products and overrides
- Customers marked Requires supervision cannot buy restricted products (ticked on the product or its category).
- To allow it: tap a staff tag, choose Authorise as the signed-in person, or enter the override code. Each one is logged with who authorised it and how.

## Payments
- Payments are electronic only: a linked card account, a card on another terminal, or bank transfer. There is no cash option anywhere.
- The default method is chosen in Payments. "Ask each time" lists every method.

## Backups
- A backup is made 8 seconds after the last change (many quick edits make one backup) in Files\Backups\Automatic. Full backups go to Files\Backups\Full.
- Each backup folder holds backup.json (everything in one file), a csv folder with one table each for customers, products, NFC links, staff, sales, sale items, calendar rules, scheduled emails, the audit log and settings, a copy of the database, and complete.txt once it finished.
- Pictures are saved once, named by their SHA-256 fingerprint. Automatic backups share one picture store (Files\Backups\Images); a full backup holds its own pictures and every customer folder, so it can be copied elsewhere on its own.
- The audit log goes in whole, with each entry's hash, so the tamper check still works after a restore.
- Restore from the JSON, the CSV tables or the database copy. Before anything changes you see how many customers, products, staff, sales, audit entries and scheduled emails the backup holds. A safety copy of the current data is made first.
- Import a backup folder: choose the folder in Import and export. It is copied in as an Imported backup, then restored the same way. Encrypted backups ask for the password they were made with.
- Email passwords, the Resend key and Xero tokens are never in backups.

## Data password and encryption
- Settings, Data password and encryption. Set a password of at least 8 characters to protect customer folders, receipts and backups. Browsing them, exporting and restoring asks for it; it stays unlocked for 15 minutes.
- Turn on encryption to encrypt every customer file and every new backup. Files get ".enc" on the end.
- Method: the password makes a key with PBKDF2-SHA256 (210,000 rounds, random salt). That key unlocks a random data key. Each file is encrypted with AES-256-CBC and sealed with HMAC-SHA256, so any change to a file is caught. (AES-GCM is not available in the Windows PowerShell 5.1 runtime, so CBC with an HMAC seal is used; it gives the same protection.)
- keyinfo.json in each backup lets that backup open on another computer with the password. Without the password an encrypted backup cannot be opened.
- Export makes a decrypted copy of a backup in Files\Exports.
## Customer folders
- Files\Customers has a folder named "Name (ID)" for each customer, with profile.jpg (or .png) and every PDF receipt.
- Folders are renamed when a name changes, duplicates are merged, and folders of deleted customers move to _Removed.

## Email
- Settings, Email: choose Resend or an SMTP server. Resend needs an API key from resend.com; SMTP needs server, port, user name and password. Both need a sender address, and a reply-to address is optional.
- Keys and passwords are encrypted with Windows (DPAPI) on this computer only.
- For SMTP use port 587 with STARTTLS. Port 465 (implicit SSL) is not supported by Windows' built-in mail sender.
- Mail goes out on a background thread, so a slow server never holds up the till. Bulk mail waits about a second between messages; Resend rate limits are retried.
- After each sale the receipt is emailed if the customer has an address. Each sale records sent, failed or skipped and which service sent it, shown in receipt history with Retry or Resend.

## Scheduled emails
- Closure emails can go now or be scheduled: 1, 2, 3 or 7 days before at 09:00, or a date and time you choose.
- Scheduled emails are kept in the database (table mail_jobs), so they survive a restart and are in every backup. The helper checks every 20 seconds and sends any that are due, to every customer with an email address at that time; {name} becomes each customer's name.
- Settings, Scheduled emails lists them with Preview, Change time, Send now and Cancel. Sent ones show how many went and how many failed. One stopped part way by a shutdown shows "Stopped part way".
- The header shows how many are waiting.
## Opening calendar and holidays
- Each rule stores exactly what it means: ruleType (date, weekly, biweekly, monthDay, nthWeekday or yearly), weekday, and ordinal (1st to 5th, or last). "First Monday" only matches the first Monday; "Monthly on the 1st" only matches day 1.
- The dialog lists the next dates a rule applies to before you save.
- A rule for a single date always wins over repeating rules. Otherwise the newest matching rule wins.
- Older rules are converted when first read.
- UK bank holidays are worked out for any year, with substitute days, for England and Wales, Scotland or Northern Ireland. You can add your own.
- Marking any day closed, holiday or not, offers the closure email.
## Customer display (second screen)
- There is only ever one display window. The helper finds it by its title, closes any extra copy, and moves it to the chosen monitor's exact position and size. The display reports in every 2 seconds, so the till knows it is open and moves it instead of opening another.
- Customer pictures show only on the display, never on the selling page.
- Each tap or customer choice brings the display to the front with that customer. Pictures are shown whole and sized by how many customers are on the order, with name, ID, badges and their items.
- If there is no second screen, the display can open as a window on this screen; set where it goes in Settings.
## Charts
- The Charts tab is open to all staff. Show revenue, transactions or customer check-ins (each tag tap or customer choice is a check-in).
- Ranges: one day (each hour, 30 or 15 minutes), 7, 30 or 90 days, 12 months, or your own dates. Zoom in and out with the buttons, the mouse wheel or a pinch, and drag to move along. The scale fits the highest bar shown.
- Below: busiest day, busiest two hours, quietest hour, a day-of-week chart and a weekday by hour grid, then top products, categories and payment methods.

## Xero (optional)
- Settings, Xero. Create an app at developer.xero.com, add the redirect address Touch POS shows, then enter its client ID (and secret if it has one) and press Connect. Sign-in uses OAuth 2.0 with PKCE in your web browser.
- Tokens are encrypted with Windows (DPAPI). Choose the organisation if there is more than one. The status shows connected, last sync and the last problem.
- Map a sales account code, an optional tax type, and an account for each payment method. Each sale is sent as an authorised sales invoice (amounts include tax), with the customer as the contact, and a payment against the mapped account. Changed prices and their reasons go in the line description.
- Xero IDs are stored with each sale and customer, so nothing is sent twice. Failed sales are listed with Retry. Every sync is in the audit log.

## Audit log
- Every change is compared before and after when it is saved, and written to the audit table: time, full name, staff ID, role, how they signed in (PIN or NFC tag), who authorised it, kind, action, record, summary and before and after values.
- Each entry includes a SHA-256 hash of itself and the entry before it. "Check the log has not been altered" recalculates the chain and names the first entry that does not match.
- Categories include Sales, Customers, Stock, Staff, Settings, Email, Backups, Security and Xero.
- There is no way in the program to edit or delete entries. Only administrators see the log; it can be searched, filtered and exported to CSV.

## Who can do what
- Sales staff: sign in, sell, view Charts, open customers by tag, authorise overrides, send receipts, buy for themselves and change their own prices.
- Administrators: everything, including staff, roles, restricted products, email settings, the calendar, closure and scheduled emails, backups and restore, the data password, Xero, the audit log and NFC settings.
- These checks are made in the app. The helper only accepts requests carrying its key from this computer, so treat the till computer itself as trusted.

## Theme
- The tech theme is on by default, on the till and the customer display. Settings can switch back to the original look.
- The header shows status labels: Encrypted or Not encrypted (and locked), emails scheduled, and Xero connected or needing attention.

## Testing done
- 2.0.0, in hidden Edge against a test copy of the helper: first and last Monday rules across January to June 2026, "1st of the month" matching day 1 only, a single-date rule winning, payment choices without cash, only one display window opened when asked three times, no pictures on the selling page, Charts for sales staff with day view and zoom, a backup with JSON, CSV and database copy, reloading it from CSV with the picture link, a scheduled email in the queue and header, and the closure email form. The helper alone: data password, encryption, wrong password refused, unlock, backup files, scheduled email jobs, check-ins and the Resend setting.
- Earlier versions: audit entries and the tamper check, the A to Z picker, staff buying for themselves, receipts in customer folders, email status and retry, bank holidays, overrides, display cards, linking unknown tags.
- Not yet tested: sending through Resend or a real mail server, a real Xero organisation, a real NFC reader, a real second monitor, importing an encrypted backup on another computer.
