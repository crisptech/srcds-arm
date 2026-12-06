# Free CS:S server on Oracle Cloud (step by step)

Oracle Cloud's "Always Free" tier includes an ARM virtual machine with up to 4 CPU cores and
24 GB of RAM, plus 10 TB of outgoing traffic per month. That is plenty for a CS:S server.
This guide takes about 30 minutes, most of it waiting.

What you need: an email address, a phone number and a credit or debit card. Oracle uses the card
to verify you are a real person. Always Free resources are not charged.

## 1. Create the account

1. Go to <https://signup.cloud.oracle.com> and sign up.
2. **Home region:** pick the region closest to your players. **You cannot change it later**, and
   free VMs can only be created in your home region.
3. Finish the card verification. Oracle may place a small temporary hold on the card.

## 2. Create an SSH key on your PC

SSH is how you log in to the server. On Windows, open PowerShell and run:

```powershell
ssh-keygen -t ed25519 -f "$env:USERPROFILE\.ssh\oracle_css"
```

Press Enter twice for no passphrase (or set one). This makes two files:
`oracle_css` (private, never share it) and `oracle_css.pub` (public, you upload this).

## 3. Create the virtual machine

1. In the Oracle console, open the menu: **Compute > Instances > Create instance**.
2. **Name:** anything, for example `css-server`.
3. **Image and shape > Edit:**
   - Image: **Canonical Ubuntu 24.04** (pick the normal one, not "Minimal").
   - Shape: **Change shape > Ampere > VM.Standard.A1.Flex**.
   - Set **2 OCPUs** and **12 GB memory**. (Free allowance is 4 OCPU / 24 GB in total, so this leaves room for a second server.)
4. **Networking:** keep the defaults (new VCN and public subnet), and make sure
   **Assign a public IPv4 address** is on.
5. **Add SSH keys:** choose **Upload public key files** and pick `oracle_css.pub`.
6. Click **Create**. After a minute or two the state turns green: **Running**.
   Copy the **Public IP address** from the instance page.

**"Out of capacity" error?** Free ARM machines are popular. Try another **Availability domain**
in the Placement section, or try again later. Upgrading the account to "Pay As You Go" usually
fixes it right away, and Always Free resources stay free on that plan (you only pay if you create
something beyond the free limits).

## 4. Open the game ports in Oracle's firewall

Oracle has a firewall in front of the VM (the "Security List"). The installer opens the firewall
inside the VM, but this one has to be opened in the console:

1. On the instance page, click the **subnet** link, then **Security Lists > Default Security List**.
2. **Add Ingress Rules**, one for each line below. Source CIDR is `0.0.0.0/0` for all of them.

| IP protocol | Destination port | What it is for |
|---|---|---|
| UDP | 27015 | the game itself (required) |
| TCP | 27015 | RCON remote console and the server browser (required) |
| TCP | 27080 | FastDL map downloads (only with `--fastdl`) |
| UDP | 27020 | SourceTV (only with `--sourcetv`) |

Running a second server on port 27016? Add the same rules for that port.

## 5. Log in and install

From PowerShell (replace the IP):

```powershell
ssh -i "$env:USERPROFILE\.ssh\oracle_css" ubuntu@203.0.113.10
```

Type `yes` the first time. You are now on the server. Run:

```bash
git clone https://github.com/crisptech/srcds-arm.git
cd srcds-arm
sudo ./install.sh --name css --slots 24 --sourcemod
```

The first run builds box64 and downloads the game (about 15-25 minutes). At the end it prints
how to check the server and where the RCON password is.

## 6. Connect

In CS:S, open the console (`~`) and type `connect 203.0.113.10:27015` with your IP.

## 7. Open the admin panel

On your PC, double-click `admin\open-admin.cmd` from a copy of this repo (download it as a ZIP
from GitHub if you do not use git). Enter the server IP, `ubuntu` and your key file
(`oracle_css`) the first time. The panel opens in your browser. The **Health check** tab tells
you if anything is wrong and how to fix it.

## Keeping it free and running

- Oracle may reclaim Always Free VMs that look idle for 7 days: CPU (95th percentile), network
  and memory all under 20%. A busy server is fine, but a mostly empty one can count as idle,
  especially with a big memory allowance. Accounts upgraded to Pay As You Go are not subject to
  this idle reclaim. Check Oracle's current Always Free rules for details.
- Stay within 4 OCPUs and 24 GB RAM in total across all your A1 VMs, and within 200 GB of disk.
- Reboots are fine: the server starts automatically (`systemctl status srcds@css`).
