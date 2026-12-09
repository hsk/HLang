(* 逆アセンブルの注釈（ラベル・コメント・データの形式・バンク）、組み立て直し、取り出し、分割、改名 *)
open Hlang

let fails = ref 0
let check name b = if not b then (incr fails; Printf.printf "NG %s\n" name)
let has s sub =
  let n = String.length sub in
  let rec f i = i + n <= String.length s && (String.sub s i n = sub || f (i + 1)) in
  f 0

let text ?asm ?auto ?bank_files ?mapper ?(org = 0x4000) ?from ?stop ann rom =
  let lines, warns = Ann.run (Ann.parse ann) ?asm ?auto ?bank_files ?mapper ?from ?stop ~default_org:org rom in
  String.concat "\n" lines ^ "\n", warns

(* 組み立て直す。include は parts から読む *)
let build ?(parts = []) src =
  try
    let _, bin, _ = Zma.assemble ~read:(fun n -> List.assoc n parts) src in
    bin
  with Asm.Error m -> Printf.printf "組み立てのエラー: %s\n" m; ""

(* 逆アセンブル → 組み立て直すと元のバイト列、取り出し → もう一度逆アセンブルすると同じ出力 *)
let round name ?mapper ?org ann rom =
  let src, _ = text ~asm:true ?mapper ?org ann rom in
  check (name ^ ": 組み立て直し") (build src = rom);
  let ann' = Ann.extract ~old:ann src in
  (match text ~asm:true ?org ann' rom with
   | src', _ ->
     if src' <> src then (print_string src; print_string "----\n"; print_string ann'; print_string "----\n"; print_string src');
     check (name ^ ": 取り出して作り直すと同じ") (src' = src)
   | exception Ann.Error (ln, m) -> check (Printf.sprintf "%s: 取り出した注釈が読めない %d %s" name ln m) false)

let bytes l = String.init (List.length l) (fun i -> Char.chr (List.nth l i))

(* 4000: call 4010 / ld a,(c000) / ld hl,4014 / in a,(98) / jr 400a / ret / (400e) db 12 34
   4010: call a2 / ret / (4014) dw 4010 4013 1234 / "HI" *)
let rom =
  bytes [ 0xcd; 0x10; 0x40; 0x3a; 0x00; 0xc0; 0x21; 0x14; 0x40; 0xdb; 0x98; 0x18; 0x00; 0xc9; 0x12; 0x34;
          0xcd; 0xa2; 0x00; 0xc9; 0x10; 0x40; 0x13; 0x40; 0x34; 0x12; 0x48; 0x49 ]

let ann =
  "# test\nlabel 0x4010 print\nlabel $4014 table\nlabel 0xc000 score\nlabel 0x0098 vdp\nlabel 0x401a msg\n\
   comment 0x4010 一文字を出す\ncomment 0x4010 二行目 ; 記号入り\n\
   data 0x400e-0x400f db\ndata table ptr\ndata 0x401a-0x401b text\n"

let () =
  let out, w = text ann rom in
  check "警告なし" (w = []);
  check "call のラベル" (has out "call print");
  check "メモリ参照のラベル" (has out "ld a,(score)");
  check "ld の即値のラベル" (has out "ld hl,table");
  check "ポート番号は名前にしない" (has out "in a,(0x98)  ; MSX VDP data");
  check "自動のラベル" (has out "L400d:\n" && has out "jr L400d");
  check "ラベルの行とコメント" (has out "; 一文字を出す\n; 二行目 ; 記号入り\nprint:\n");
  check "BIOS の名前" (has out "call 0xa2  ; BIOS chput");
  check "db" (has out "db 0x12,0x34");
  check "ptr" (has out "dw print,L4013,0x1234");
  check "text" (has out "db 0x48,0x49  ; \"HI\"");
  check "auto:false" (not (has (fst (text ~auto:false ann rom)) "L400d"));
  round "基本" ann rom;
  round "注釈なし" "" rom;
  (* 本物の ZMA に合わせた書き方。im はバイトで書き、取り出してもデータにしない *)
  let z = bytes [ 0xed; 0x56; 0xe9; 0xdd; 0xe9 ] in
  let src, _ = text ~asm:true "" z in
  check "im と jp hl" (has src "defb 0xed,0x56" && has src "im 1" && has src "jp hl" && has src "jp ix");
  round "im と jp hl" "" z;
  check "im はデータにしない" (not (has (Ann.extract src) "data "));
  (* 本物の ZMA があれば、そちらでも組み立てて比べる *)
  (match Sys.getenv_opt "ZMA" with
   | Some zma ->
     let s = Filename.temp_file "hl" ".asm" and o = Filename.temp_file "hl" ".bin" in
     List.iter (fun (name, a, r) ->
         let src, _ = text ~asm:true a r in
         Out_channel.with_open_bin s (fun c -> output_string c src);
         (* ZMA は / で始まる引数をオプションとみなすので、そのフォルダで相対の名前で呼ぶ *)
         ignore (Sys.command (Printf.sprintf "cd %s && %s %s %s > %s 2>&1" (Filename.quote (Filename.dirname s)) (Filename.quote zma)
                                (Filename.basename s) (Filename.basename o) Filename.null));
         check (name ^ ": 本物の ZMA") (In_channel.with_open_bin o In_channel.input_all = r))
       [ "基本", ann, rom; "im と jp hl", "", z ]
   | None -> ());
  (* 命令の途中と ROM の外のラベルは、名前 := 値 にする *)
  let out, _ = text ~asm:true "label 0x4001 patch\nlabel 0x00a2 chput\n" rom in
  check "命令の途中" (has out "patch := 0x4001");
  check "ROM の外" (has out "chput := 0x00a2" && has out "call chput");
  round "命令の途中と外" "label 0x4001 patch\nlabel 0x00a2 chput\n" rom;
  round "命令の途中を指す飛び先" "label 0x4001 patch\n" (bytes [ 0x32; 0x01; 0x40; 0xc9 ]);
  let _, w = text "comment 0x4001 途中\n" rom in
  check "出せないコメントの警告" (List.length w = 1);
  (* 一部だけ出しても、組み立て直せる *)
  let src, _ = text ~asm:true ~from:0x10 ~stop:0x14 ann rom in
  check "一部" (build src = String.sub rom 0x10 4);
  (* 命令でないバイトと、端で切れた命令。取り出しても data にならない *)
  let bad = bytes [ 0xed; 0x00; 0xdd; 0x00; 0xc9; 0xc3; 0x00 ] in
  round "命令でないバイト" "" bad;
  check "命令でないバイトはデータにしない" (not (has (Ann.extract (fst (text ~asm:true "" bad))) "data "));
  (* 取り出し: 行末のコメント、名前を直接書き換えたもの、同じ行のラベル *)
  let edited = "    org 0x4000\n; 前\nmain: call 0x4010 ; 4000: cd 10 40 ; 後ろ\n    ret ; 4003: c9\n" in
  let ex = Ann.extract edited in
  check "取り出し" (has ex "label   0x4000 main\n" && has ex "comment 0x4000 前\ncomment 0x4000 後ろ\n");
  (* 分割と結合 *)
  let ann7 = ann ^ "file 0x4000 a.asm\nfile 0x4010 b.asm\n" in
  let src, _ = text ~asm:true ann7 rom in
  check "FILE の区切り" (has src "; --- FILE: a.asm ---\n    org 0x4000\n" && has src "; --- FILE: b.asm ---\n");
  let main, parts = Ann.split src in
  check "split" (List.map fst parts = [ "a.asm"; "b.asm" ] && has main "include \"a.asm\"\ninclude \"b.asm\"\n");
  check "join で元に戻る" (Ann.join ~read:(fun n -> List.assoc n parts) main = src);
  check "分けたまま組み立てる" (build ~parts main = rom);
  check "取り出しが file を残す" (has (Ann.extract src) "file    0x4000 a.asm\nfile    0x4010 b.asm\n");
  round "file つき" ann7 rom;
  (* バンク: ASCII8 の 5 バンク。バンク 3 と 4 は 0xa000 に現れる *)
  let bank l = let s = bytes l in s ^ String.make (0x2000 - String.length s) '\000' in
  let mrom =
    bank [ 0xcd; 0x00; 0x60; 0xcd; 0x00; 0xa0; 0xc9 ] ^ bank [ 0xc9 ] ^ bank [ 0xc9 ]
    ^ bank [ 0xcd; 0x04; 0xa0; 0xc9; 0xc9 ] ^ bank [ 0xcd; 0x00; 0x40; 0xc9; 0x00; 0xa0 ] in
  let mann = "mapper ascii8\nlabel 0x6000 sub1\nlabel 3:0xa000 stage3\nlabel 4:0xa000 stage4\nlabel 0x4000 boot\n\
              data 4:0xa004-4:0xa005 ptr\n" in
  let out, _ = text mann mrom in
  check "固定のバンクへの呼び出し" (has out "call sub1" && has out "call boot");
  check "切り替える窓は数のまま" (has out "call 0xa000");
  check "同じバンクの中" (has out "call L03_a004" && has out "03:a004");
  check "バンクの表" (has out "04:a004") ;
  check "バンクの表の中身" (has out "dw stage4");
  let src, _ = text ~asm:true ~bank_files:true mann mrom in
  check "バンクの組み立て直し" (build src = mrom);
  check "バンクごとの区切り" (has src "; --- FILE: bank04.asm ---");
  round "バンク" mann mrom;
  check "バンクを書かない番地はエラー" (try ignore (text "mapper ascii8\nlabel 0xa000 x\n" mrom); false with Ann.Error _ -> true);
  let out, _ = text "mapper ascii8\nbank 3-4 0x8000\nlabel 4:0x8000 moved\n" mrom in
  check "bank で窓を変える" (has out "moved:\n");
  (* SMS（Sega マッパー） *)
  let b16 l = let s = bytes l in s ^ String.make (0x4000 - String.length s) '\000' in
  let srom = b16 [ 0xcd; 0x00; 0x40; 0xc9 ] ^ b16 [ 0xc9 ] ^ b16 [ 0x21; 0x00; 0x80; 0xc9 ] in
  round "SMS のバンク" "mapper sega\nlabel 2:0x8000 data2\nlabel 0x4000 f\n" srom;
  (* でたらめなバイト列でも、組み立て直せて、取り出しも往復する *)
  let st = Random.State.make [| 7 |] in
  for i = 1 to 30 do
    let r = String.init 600 (fun _ -> Char.chr (Random.State.int st 256)) in
    let a = Printf.sprintf "label 0x%04x one\nlabel 0x%04x two\ncomment 0x4000 頭\ndata 0x%04x-0x%04x %s\n"
        (0x4000 + Random.State.int st 300) (0x4300 + Random.State.int st 300)
        0x4100 (0x4100 + Random.State.int st 60) (List.nth [ "db"; "dw"; "ptr"; "text" ] (i mod 4)) in
    round (Printf.sprintf "乱数 %d" i) a r;
    round (Printf.sprintf "乱数 %d（0 番地）" i) ~org:0 "" r
  done;
  (* 改名 *)
  let src = "sub1:  call sub1   ; sub1 を呼ぶ\n  defb \"sub1\",';'\n  jp sub12\n  ld a,[sub1+1]\n" in
  let r, n = Ann.rename_source ~old:"sub1" ~nw:"foo" src in
  check "改名の数" (n = 3);
  check "改名の結果" (r = "foo:  call foo   ; sub1 を呼ぶ\n  defb \"sub1\",';'\n  jp sub12\n  ld a,[foo+1]\n");
  let r, n = Ann.rename_ann ~old:"table" ~nw:"tbl" ann in
  check "注釈の改名" (n = 2 && has r "label   $4014 tbl" && has r "data    tbl ptr" && has r "comment 0x4010 一文字を出す");
  check "改名した注釈が読める" (has (fst (text r rom)) "ld hl,tbl");
  check "重なる名前" (try ignore (Ann.rename_ann ~old:"table" ~nw:"PRINT" ann); false with Ann.Error _ -> true);
  (* 書き方の誤り *)
  let err a = try ignore (text a rom); false with Ann.Error _ -> true in
  check "知らない形式" (err "data 0x4000-0x4001 xx\n");
  check "レジスタと同じ名前" (err "label 0x4000 HL\n");
  check "同じ名前が 2 か所" (err "label 0x4000 x\nlabel 0x4001 X\n");
  check "ラベルがない" (err "data nothing dw\n");
  check "ROM の外の data" (err "data 0x8000-0x8001 db\n");
  (* 入口・跳び表・自己書き換えと、到達可能性の解析（--reach） *)
  let rrom = bytes [ 0xcd; 0x06; 0x40; 0xe9; 0x00; 0x00; 0xc9; 0x00; 0x06; 0x40; 0x03; 0x40 ] in
  let rann = "entry 0x4000\njtbl 0x4008 2 2\nsmc 0x4006 0x4000 op a,(ix+E)\n" in
  let rout = String.concat "\n" (Reach.run (Ann.parse rann) ~default_org:0x4000 ~entries:[] ~truth:None rrom) in
  check "reach の命令の数" (has rout "命令の開始 3 件");
  check "reach の間接分岐" (has rout "jp (hl)");
  check "reach の未到達" (has rout "4004-4005" && has rout "4007-4007");
  check "reach の自己書き換え" (has rout "op a,(ix+E)");
  let rout = String.concat "\n"
      (Reach.run (Ann.parse (rann ^ "data 0x4006-0x4006 db\n")) ~default_org:0x4000 ~entries:[] ~truth:None rrom) in
  check "reach の競合" (has rout "データとして注釈されています");
  let out, _ = text rann rrom in
  check "smc のテンプレート表示" (has out "op a,(ix+E)");
  check "jtbl の書式エラー" (err "jtbl 0x4000 5 2\n");
  check "smc の書式エラー" (err "smc 0x4000 0x4001\n");
  if !fails > 0 then exit 1 else print_endline "ann: ok"
