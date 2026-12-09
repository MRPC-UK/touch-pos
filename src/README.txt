TOUCH POS FOR WINDOWS  (version 2.0.0)
======================================
Needs nothing except Windows 10 or 11 (32-bit or 64-bit). Opens in its own window using the
Microsoft Edge engine that is part of Windows. Works without internet (except downloading
customer pictures from web addresses).

INSTALL / UPDATE: run Setup-TouchPOS-2.0.0.cmd. Running Setup again offers update or uninstall.
Updating keeps all your data.

SELLING PAGE
  Search products, arrange them your own way (Arrange button: move with the arrows, or switch
  on Free layout and drag cards anywhere). Each sales person has their own layout.
  Several people on one order: use + Add person (or scan another credential). Tap a person to
  add products for them. Everyone gets their own receipt; the buyer also gets a receipt that lists
  what they bought for other people.
  A customer who requires supervision can buy only 1 box at a time (tick "Box item" on a product,
  or use the setting for any product). Enter the override code to allow more: for that customer,
  or for everyone until you turn it off (a red bar reminds you while it is on).

SCREEN
  A- / A+ buttons, Ctrl + mouse wheel, or pinch to zoom. The keyboard button shows an on-screen
  keyboard. Scroll bars are hidden; lists scroll, toolbars stay put. Esc closes a box, Enter does
  the main action. The till locks after the idle time set in Settings: unlock with your PIN
  (no OK needed) or your NFC tag. Forgot PIN emails an administrator, who can issue a
  temporary PIN (Staff and credentials > Temp PIN).

NFC READERS AND TAGS
  Touch POS keeps the NFC reader listening all the time; there is nothing to press before a tap.
  It works with PC/SC readers (for example ACR122U) and with readers that type like a keyboard.
  The NFC button at the top shows "NFC on" while listening and lets you choose the reader.
  Admin > Settings > NFC, profiles and theme also chooses the reader.
  Link a tag: open the customer's credential, press Read NFC tag, then tap the tag. The tag ID,
  who linked it and when are saved and go into every backup. Read new NFC tag replaces it,
  Unlink tag removes it. A tag can belong to one person only; you are asked before it moves.
  Staff badges work the same way from Staff and credentials, and sign the staff member in.
  On the selling page a tap adds that customer and opens their profile. An unknown tag asks
  whether to link it to a customer or make a new customer.

RESTRICTED PRODUCTS
  Tick "Restricted" on a product, or tick whole categories in Settings. A customer who requires
  supervision cannot buy them unless a supervisor enters the override code. Overrides are logged
  in Settings (Override log).

CUSTOMER PROFILES AND THE SECOND SCREEN
  When a customer is scanned or tapped, their profile opens on the second screen if there is
  one, otherwise in a pop-up on the till. With several people on one order, all of them are shown
  side by side. Change this in Settings > Open customer profiles on.

TECH THEME
  Touch POS starts in the tech theme (dark, neon blue). Untick Settings > Tech theme for the
  original look. The customer display follows the same choice.

PICTURES ON RECEIPTS
  PDF receipts show the customer's picture at the top, kept in proportion. Without a picture
  the first letter of their name is shown instead.

WHO CAN DO WHAT
  Sales staff sign in, scan and tap customers, and link customer tags. Administrators also
  manage staff and badges, mark products restricted, choose the NFC reader, back up and restore,
  and see the override log.

PRODUCTS: SELECTING SEVERAL AT ONCE
  Admin > Stock and forecast: tick products (or Select all) to Move selected to a category or
  Delete selected. Deleted products go to Historic products and stay on past receipts.
  Admin > Historic products: tick products (or Select all) to Restore selected, or Delete
  selected forever (asks once, then the override code once for the whole selection).

TWO MONITORS
  Settings > Monitors > Detect monitors: choose which monitor Touch POS opens on and which one the
  customer display uses. "Second screen" on the customer card or profile opens a large display
  window that follows the till.

DATABASE AND CUSTOMER IMPORT
  All data (customers with their pictures, products, sales, staff and settings) is kept in a
  SQLite database: C:\ProgramData\TouchPOS\touchpos.db. A small hidden helper starts with
  Touch POS to look after it. Always start Touch POS from its shortcut so the helper runs.
  Import a customer list (.csv or .json) in the administrator area > Import and export. Picture
  web addresses in the file (columns such as Photo URL, photo_url, picture or image) are downloaded
  straight away and stored in the database. Google Drive and Dropbox share links work too.
  Column names are matched loosely: a name column, or First name and Last name, plus email, phone,
  mobile, address, status, nickname and a member number such as Hello Club id. Supervision comes
  from Shoot unaccompanied and Probationary safety, the 8 ring from 8-ring group signed off and
  Signed off by. Dates such as 14/05/2025 are read day first. Importing the same list again
  updates members (matched by member number or email) instead of adding them twice.
  Data from version 1.3.0 moves into the database by itself the first time 1.4.0 starts.

FILES
  Settings > Where to save files lets you choose folders for receipts, backups and exports.
  By default files go to C:\ProgramData\TouchPOS\Files. Receipts are saved automatically.

OVERRIDE CODE (2 to 8 digits): Settings. It also protects permanent deletion.

NEW IN 1.7.0
  Backups: the database is copied a few seconds after every change (Admin > Import and export
  shows the last backup and lets you choose how many to keep). Full backup now also saves all
  pictures and customer folders. Restore any backup from the same page; the data as it is now is
  backed up first.
  Customer folders: C:\ProgramData\TouchPOS\Files\Customers has a folder for each customer with
  their profile picture and every PDF receipt. Open it from the customer's credential box.
  Email: set up your mail server in Settings > Email (SMTP), then receipts are emailed as soon as
  a sale is complete. The password is stored encrypted on this computer and never in backups.
  Use port 587 with STARTTLS.
  Holidays: UK bank holidays (choose your region) and your own holidays show on the calendar.
  Tap one to say whether the shop is open or closed, then email all customers about a closure.
  Staff tags: tap to sign in. A staff member can link their own customer profile and buy for
  themselves, including changing the price on their own purchase. Administrators can change any
  price. Receipts show the normal price and who changed it. A staff tag tap also authorises an
  override.
  Unknown tags can be linked to a customer, a staff member, or a new customer.
  Pick customer lists everyone A to Z, with supervision and 8 ring badges.
  Customer display: whole pictures (never cropped), each customer's items under their card, and
  tap a picture for the full profile.
  Audit log (Admin > Audit log): who did what and when, who authorised it, before and after.
  Search, filter, export to CSV, and check the log has not been altered.

NEW IN 2.0.0
- Payments are electronic only: card (linked or another terminal) and bank transfer. Cash is gone.
- QR codes, wallet passes and NFC tag writing are gone. NFC tags are still read and linked to customers and staff.
- Customer pictures no longer show on the selling page. They show on the customer display only.
- The customer display is one window on the chosen monitor. Opening it again moves the same window, never a new one.
- Backups are saved as JSON, CSV tables and a database copy, with pictures. Import a backup folder from Admin, Import and export.
- Data password: protects customer folders and backups, with optional encryption (AES-256, PBKDF2 key).
- Email through Resend or your own SMTP server. Each email status shows which one sent it.
- Closure emails can be sent now or scheduled. Admin, Settings, Scheduled emails lists them to preview, move, send early or cancel.
- Opening calendar rules are exact: 1st, 2nd, 3rd, 4th or last weekday of the month, or a date. A single-date rule always wins. The dialog lists the dates a rule applies to before you save.
- Charts tab for all staff: revenue, transactions or check-ins, by day, week, months or your own dates; one day by hour, 30 or 15 minutes; zoom and drag; busiest day and time, quietest time, and a weekday by hour grid.
- Optional Xero link: sends each sale as an invoice, with payment, to the organisation you choose.

NEW IN 1.7.1
  Receipt history shows whether each receipt was emailed, with Retry or Resend.
  Customer folders have a Send button for each receipt.
  A closed holiday on the calendar offers Notify customers of closure.
  Change order amount: a new total or a percentage discount for the lines you may change.
  Changing the opening rules lists any holidays they would open on, to decide.
