# How Touch POS works (version 1.7.1)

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

## Backups
- A copy of the database is made 8 seconds after the last change (so many quick edits make one backup), kept in Files\Backups\Automatic. The number kept is set in Import and export.
- A full backup also copies product and customer pictures and every customer folder (Files\Backups\Full).
- The database holds customers, tags, staff links, products, sales, settings and the audit log, so every backup has all of them.
- Restoring first makes a safety backup of the data as it is now, then replaces the data and puts customer folders back. The audit log is kept and the restore is recorded in it.
- The email password is never in backups or exports.

## Customer folders
- Files\Customers has a folder named "Name (ID)" for each customer, with profile.jpg (or .png) and every PDF receipt.
- Folders are renamed when a name changes, duplicates are merged, and folders of deleted customers move to _Removed.

## Email
- Settings, Email (SMTP): server, port, STARTTLS or none, user name, password, sender. The password is encrypted with Windows (DPAPI) on this computer only.
- Port 587 with STARTTLS works with most providers. Port 465 (implicit SSL) is not supported by Windows' built-in mail sender.
- Mail goes out on a background thread, so a slow server never holds up the till. Bulk mail waits about a second between messages.
- After each sale the receipt is emailed if the customer has an address. Each sale records sent, failed or skipped, shown in receipt history with Retry or Resend. You can also send from the customer's folder.

## Opening calendar and holidays
- UK bank holidays are worked out for any year, including substitute days, for England and Wales, Scotland or Northern Ireland. You can add your own holidays.
- Holidays are marked on the calendar. Tapping one asks whether the shop is open (with hours) or closed. When opening rules change, or Settings opens, holidays that the rules would open on are listed to decide.
- A closed holiday offers Notify customers of closure: an editable message with the dates, holiday name and reopening day, the number of customers, progress while sending, and a warning before sending the same closure twice.

## Customer display (second screen)
- The chosen monitor is remembered by its name and position. The helper opens the display window at that monitor's exact position and size, and the window keeps itself there. If the monitor is missing you get a warning.
- Each tap or customer choice brings the display to the front with that customer.
- Pictures are shown whole (object-fit: contain), sized by how many customers are on the order. Under each picture: name, ID, supervision and 8 ring badges, and that customer's items with prices (old prices crossed out). Items not assigned to anyone are listed separately.
- Tapping a picture opens the full profile, with a Back button.
- If there is no second screen, the same cards appear in a pop-up on the till.

## Audit log
- Every change is compared before and after when it is saved, and written to the audit table: time, full name, staff ID, role, how they signed in (PIN or NFC tag), who authorised it, kind, action, record, summary and before and after values.
- Each entry includes a SHA-256 hash of itself and the entry before it. "Check the log has not been altered" recalculates the chain and names the first entry that does not match.
- There is no way in the program to edit or delete entries. Only administrators see the log; it can be searched, filtered and exported to CSV.

## Who can do what
- Sales staff: sign in, sell, open customers by tag, authorise overrides, send receipts, buy for themselves and change their own prices.
- Administrators: everything, including staff, roles, restricted products, email settings, the calendar, closure emails, backups and restore, the audit log and NFC settings.
- These checks are made in the app. The helper only accepts requests carrying its key from this computer, so treat the till computer itself as trusted.

## Theme
- The tech theme is on by default, on the till and the customer display. Settings can switch back to the original look.

## Testing done
- Tested in hidden Edge against a test copy of the helper: audit entries and the tamper check, the A to Z picker, staff buying for themselves with changed prices and a percentage discount, receipts in customer folders, email status and retry, bank holidays for 2026 and 2027 and Scotland, tag-authorised overrides, the display cards and full profile, linking unknown tags to staff, automatic backups, full backup and restore.
- Not yet tested: a real mail server, a real NFC reader, a real second monitor.
