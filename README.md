# entra-offboarding

One script that runs a complete, logged offboarding for a Microsoft 365 / Entra ID user. It does the steps in the right order, so nothing is lost and nobody keeps access by accident.

## What it does, in order

1. **Snapshots** the user's groups, licences and Intune devices to a JSON log first, so every change can be reversed.
2. **Blocks sign-in** and **revokes all sessions** and refresh tokens.
3. **Mailbox** (optional): converts it to a shared mailbox, gives the manager Full Access, and sets an out-of-office reply.
4. **Removes group memberships**: security and Microsoft 365 groups through Graph, distribution lists through Exchange Online. It skips dynamic and on-prem-synced groups and lists them in the log.
5. **Removes directly assigned licences.** Group-based licences drop off automatically when step 4 removes the groups. If the shared mailbox is over 50 GB, it keeps the licence and warns you.
6. **Lists the user's Intune devices** so you can retire or wipe them. It never wipes anything automatically.

Order matters: converting the mailbox **before** removing the licence keeps the data. The other way round, the mailbox gets deleted after 30 days.

## Usage

```powershell
./Start-Offboarding.ps1 -UserPrincipalName jdoe@contoso.com -ManagerUpn boss@contoso.com `
    -ConvertToShared -AutoReplyMessage 'Jane has left the company. Please contact boss@contoso.com.' -WhatIf
```

Run it with `-WhatIf` first. Without it, the script asks for confirmation before it changes anything (`ConfirmImpact = High`).

## Requirements

- `Microsoft.Graph` and `ExchangeOnlineManagement` modules
- Graph scopes: `User.ReadWrite.All`, `GroupMember.ReadWrite.All`, `User.RevokeSessions.All`, `LicenseAssignment.ReadWrite.All`, `DeviceManagementManagedDevices.Read.All`
- An Exchange role that can manage recipients (for example Recipient Management)

## Licence

MIT
