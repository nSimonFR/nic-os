# RetroArch: the Deck's printed A, B, X, Y press the same letter on the console. Read-only remaps,
# one per core; a new core needs its name here (RetroArch's, as in config/<core>/).
{ lib, ... }:
let
  # What the core receives (0 = b, 1 = y, 8 = a, 9 = x) from RetroArch's a, b, x, y: the Deck's B, A, Y, X.
  remap = a: b: x: y: files: {
    home.file = lib.genAttrs' (lib.splitString "," (lib.replaceStrings [ "\n" ] [ "" ] files)) (file: {
      name = ".var/app/net.retrodeck.retrodeck/config/retroarch/config/remaps/${
        if lib.hasInfix "/" file then file else "${file}/${file}"
      }.rmp";
      value = {
        force = true; # over RetroArch's own file
        text = lib.concatMapStrings (p: ''
          input_player${p}_btn_a = "${toString a}"
          input_player${p}_btn_b = "${toString b}"
          input_player${p}_btn_x = "${toString x}"
          input_player${p}_btn_y = "${toString y}"
          ${lib.optionalString (file == "Gambatte") ''
            input_player${p}_btn_l = "-1"
            input_player${p}_btn_r = "-1"
          ''}'') (lib.stringToCharacters "1234");
      };
    });
  };
in
{
  imports = [
    (remap 0 8 1 9 ''
      Azahar,Beetle GBA,Beetle VB,Citra,Citra2018,DeSmuME,DeSmuME 2015,DoubleCherryGB,FCEUmm,Gambatte,
      Gearboy,Handy,Mednafen bSNES,Mesen,Mesen-S,Meteor GBA,Nestopia,NooDS,Panda3DS,PokeMini,Potator,
      QuickNES,SameBoy,SameDuck,Snes9x,Snes9x 2002,Snes9x 2005,Snes9x 2005 Plus,Snes9x 2010,Supafaust,
      TGB Dual,VBA Next,VBA-M,bSNES,bsnes,bsnes-hd beta,bsnes-jg,bsnes-mercury,bsnes2014,dolphin-emu,
      fixGB,fixNES,gpSP,holani,mGBA,melonDS,melonDS DS'')
    (remap 0 8 9 1 "Beetle WonderSwan,Virtual Jaguar")
    (remap 1 0 9 8 "Mupen64Plus-Next,ParaLLEl N64")
    # Mega Drive and 3DO: A, B, C on the Deck's A, B, X.
    (remap 0 1 9 8 "Genesis Plus GX,Opera,PicoDrive")
    # Buttons 1 and 2: the ROM folder's remap wins over the core's.
    (remap 8 0 9 1 ''
      Genesis Plus GX/gamegear,Genesis Plus GX/mark3,Genesis Plus GX/mastersystem,Genesis Plus GX/sg-1000,
      PicoDrive/gamegear,PicoDrive/mark3,PicoDrive/mastersystem,PicoDrive/sg-1000'')
  ];
}
