# Own T3 Code shortcuts only: T3 writes its defaults into keybindings.json itself.
# Home Manager merges these on activation (by key + `when`) and T3 keeps editing
# the file. Commands must exist in the running T3 version.
{
  programs.t3code = {
    enable = true;
    package = null; # each host installs its own T3
    keybindings = [ ];
  };
}
