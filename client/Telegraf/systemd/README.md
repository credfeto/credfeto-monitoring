# Telegraf systemd files

Copies of `roles/telegraf/files` in
[credfeto-setup-arch-vm](https://github.com/credfeto/credfeto-setup-arch-vm),
installed by `../install.sh` on systemd hosts. Keep them in step: change them
there first, then copy them here unchanged (their "Managed by Ansible" header
comes from that repository). The one exception is `hardening.conf`, which
leaves out `NoNewPrivileges`: these hosts run `inputs.smart` with
`use_sudo = true`, and sudo can never gain root under `no_new_privs`.
