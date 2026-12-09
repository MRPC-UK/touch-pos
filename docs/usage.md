# Touch POS usage

Touch POS needs Windows 10 or 11. It opens in its own window and works without internet, except for downloading customer pictures.

## Test it without installing
Run src\Start-TouchPOS.cmd. Add the word kiosk after it for full screen. If Touch POS has never been installed, its data is kept in src\Data, so testing this way doesn't touch an installed copy. Once it is installed, both use the shared data in C:\ProgramData\TouchPOS.

## First run
It asks you to create the first administrator: your name, an optional email, and a PIN of 4 to 8 digits. Add sales staff afterwards in Admin.

## Install
Run the newest installer in dist, for example Setup-TouchPOS-2.0.0.cmd. Older versions stay in dist, so you can go back to one. Windows asks for administrator permission. It installs to Program Files\Touch POS for all users and makes desktop and Start menu shortcuts. Running it again offers update, which keeps your data, or uninstall.

## Build the installer
After changing anything in src, rebuild the installer:
powershell -NoProfile -ExecutionPolicy Bypass -File tools\Build-Setup.ps1
It writes dist\Setup-TouchPOS-<version>.cmd, taking the version from installer_exe.ps1. Change the version there (and APPVER in index.html) before building a new release.

## Using it
The full guide is in src\README.txt. The list of every feature is in docs\features.md.

## Customer database and import
All data is kept in a SQLite database, touchpos.db, in C:\ProgramData\TouchPOS (or src\Data when testing without installing). A hidden helper looks after it and starts with Touch POS, so always start Touch POS from its shortcut or Start-TouchPOS.cmd. Opening index.html directly shows a warning that the database is not running.

To import customers: administrator area, Import and export, Choose file, then pick a .csv or .json list and choose Merge or Replace. Picture web addresses in the file (columns such as photo_url, picture or image) download straight away and are stored in the database. The Customer pictures box shows how many customers have a stored picture, and has buttons to retry. If something goes wrong, the helper writes helper.log next to the database.

## Selecting and deleting several products
Admin, Stock and forecast: tick the box beside each product, or the box at the top of the list to select all (it follows the current search and category). Then use Move selected or Delete selected. Deleted products go to Historic products.
Admin, Historic products: tick products, or Select all, then Restore selected or Delete selected forever. Deleting forever asks once and needs the override code once for the whole selection.

## NFC tags
Plug in the NFC reader and start Touch POS. The NFC button at the top reads "NFC on" when the reader is listening. To link a tag, open the customer's credential, press Read NFC tag and tap the tag. On the selling page, tapping a linked tag adds the customer and opens their profile. Settings, NFC, profiles and theme chooses the reader, where profiles open, restricted categories and the tech theme.

## Where files go
Receipts, backups and exports are saved to C:\ProgramData\TouchPOS\Files unless changed in Settings, under Where to save files.

## Email, backups and the audit log (1.7.0)
- Email: Admin, Settings, Email (SMTP). Enter the server, port 587, STARTTLS, user name, password and sender, save, then send a test email.
- Backups: Admin, Import and export, Backups. Choose how many automatic backups to keep, make a full backup, or restore one.
- Audit log: Admin, Audit log. Search, filter by kind, person or dates, export to CSV, and check the log has not been altered.
- Order amount: on the selling page, Change order amount sets a new total or a percentage discount. Staff can use it only on their own purchases.
- How each part works: docs\how-it-works.md.
- Holidays: Admin, Settings, calendar. Choose your region, add your own holidays, and decide open or closed for each.

## New in 2.0.0
- Charts tab: sales, transactions or check-ins over any range, for all staff.
- Settings: Email (Resend or SMTP), Scheduled emails, Data password and encryption, Xero.
- Import and export: Full backup now, Import a backup folder, and Restore from JSON, CSV or the database copy.
- See docs\how-it-works.md for details.
