# Put this project on your own GitHub

This folder is already a git repository with one commit.
Pick **one** way.

## A. Easiest on Windows: GitHub Desktop

1. Install GitHub Desktop: https://desktop.github.com and sign in
   with **your** GitHub account.
2. Unzip `lora_mesh_lab.zip`.
3. GitHub Desktop: **File → Add local repository…** → choose the
   `lora_mesh_lab` folder.
4. Click **Publish repository**. Done.

## B. Command line (Linux / macOS / WSL2 / Raspberry Pi)

Needs the GitHub CLI `gh` (https://cli.github.com).

```sh
cd lora_mesh_lab
./scripts/push_to_github.sh            # public repo named lora_mesh_lab
./scripts/push_to_github.sh my_name    # or choose another name
```

The first time, `gh` opens your browser to sign in to GitHub.
You never type a password into the terminal.

## C. Only a browser

1. On github.com: **+ → New repository**, name `lora_mesh_lab`,
   leave it empty, **Create repository**.
2. On the new repo page: **uploading an existing file**.
3. Drag in everything **inside** the unzipped `lora_mesh_lab` folder
   (not the `.git` folder), then **Commit changes**.

---

After uploading, teammates download it with:

```sh
git clone https://github.com/<your-account>/lora_mesh_lab.git
```

and follow `README.md`.
