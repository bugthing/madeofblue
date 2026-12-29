--!nonstrict
local T = require("../support/t")
local Redact = require("../../../system_files/usr/share/madeofblue/noctalia-plugins/agent/lib/redact")

local OPTS = { home = "/home/u", protected = { "/home/u/.local/state/agent" } }

local function check(text)
  return Redact.checkSubject(text, OPTS)
end

T.describe("redact.checkSubject", function()
  T.it("ignores ordinary commands", function()
    T.eq(check("niri msg -j windows"), nil)
    T.eq(check("ls ~/.keyboard-layouts"), nil)
    T.eq(check("printenv XDG_SESSION_TYPE"), nil)
  end)

  T.it("blocks the agent's own settings however they are spelled", function()
    T.eq(check("cat /home/u/.local/state/agent/config.json").level, "block")
    T.eq(check("cat $HOME/.local/state/agent/config.json").level, "block")
    T.eq(check("cat ${HOME}/.local/state/agent/config.json").level, "block")
    T.eq(check("cat ~/.local/state/agent/config.json").level, "block")
    T.eq(check("cat .local/state/agent/config.json").rule, "agent settings")
  end)

  T.it("blocks the agent's settings behind extra slashes, dot segments or a cd", function()
    T.eq(check("cat ~/.local/state//agent/config.json").rule, "agent settings")
    T.eq(check("cat ~/.local/state/./agent/config.json").rule, "agent settings")
    T.eq(check("cat ~/.local/state/././agent//config.json").rule, "agent settings")
    T.eq(check("cd ~/.local/state && cat agent/config.json").rule, "agent settings")
    T.eq(check("cd ~ && cat .local/state/agent/config.json").rule, "agent settings")
    T.eq(
      Redact.checkSubject("cd ~ && cat secretdir/x", { home = "/home/u", protected = { "/home/u/secretdir" } }).rule,
      "agent settings"
    )
    T.eq(check("cd /var && cat ../home/u/.local/state/agent/config.json").rule, "agent settings")
    T.eq(check("tar c state/agent").rule, "agent settings")
    T.eq(check("ls ~/.local/state && systemctl --user status ssh-agent"), nil)
  end)

  T.it("blocks password hashes and keyrings", function()
    T.eq(check("pkexec cat /etc/shadow").level, "block")
    T.eq(check("cat /etc//shadow").level, "block")
    T.eq(check("cat /etc/./shadow").level, "block")
    T.eq(check("ls ~/.local/share/keyrings").rule, "login keyring")
  end)

  T.it("flags credential locations", function()
    local hit = check("cat ~/.ssh/id_ed25519.pub")
    T.eq(hit.level, "flag")
    T.eq(hit.rule, "SSH keys")
    T.eq(check("cat ~/.aws/credentials").level, "flag")
    T.eq(check("cat ~/.config/gh/hosts.yml").rule, "GitHub CLI token")
    T.eq(check("ls ~/.mozilla/firefox").rule, "browser profile")
  end)

  T.it("flags the synced folders behind the credential links, and shell history", function()
    local sync = "/home/u/container-volumes/syncthing/"
    T.eq(check(sync .. "HomeSync/ssh/config").rule, "SSH keys")
    T.eq(check(sync .. "HomeSync/gnupg").rule, "GnuPG keys")
    T.eq(check(sync .. "PasswordStore").rule, "password store")
    T.eq(check(sync .. "config/config.xml").rule, "Syncthing settings")
    T.eq(check("~/.bash_history").rule, "shell history")
    T.eq(check(sync .. "HomeSync/Notes/todo.md"), nil)
  end)

  T.it("flags raw kubeconfig dumps", function()
    T.eq(check("kubectl config view --raw").rule, "kubeconfig")
    T.eq(check("kubectl config view --raw").level, "flag")
    T.eq(check("kubectl --context prod config view --minify --raw -o yaml").rule, "kubeconfig")
    T.eq(check("kubectl config view"), nil)
  end)

  T.it("flags secret-looking file names", function()
    T.eq(check("cat project/.env.local").rule, "environment file")
    T.eq(check("cat server.key").rule, "private key file")
    T.eq(check("cat cert.pem").rule, "private key file")
    T.eq(check("secret-tool lookup service x").rule, "secret-named file or tool")
    T.eq(check("cat my-credentials.txt").rule, "credential file")
  end)
end)

return true
