(* hlang コンパイラのコマンド。
     hlc file.hl            file.rom を作る
     hlc file.hl --asm      アセンブリを表示
     hlc file.hl --ir       中間表現を表示
     hlc file.hl --list     番地と機械語つきの一覧を表示
     hlc file.hl --syms     ラベルと番地の表を、番地の順に表示（プロファイルで番地を関数名に直すのに使う）
     hlc file.hl --run      エミュレータで走らせ、MSX の文字出力 (CHPUT) を表示
     hlc file.hl --report   関数ごとの大きさ、呼び出し規約、時間の上限、RAM の使い道を表示
     -O0 を付けると最適化しない（変数をすべてメモリに置く）
     -sms を付けると、セガ・マスターシステムの ROM（file.sms）を作る
     -r800 を付けると、掛け算に R800 の命令（mulub、muluw）を使う。Z80 では動かない
     hlc file.hl --zma      ZMA の書き方のアセンブリを表示（HRA! さんの zma で組み立てられる）
     hlc file.zma           ZMA（.zma .asm .z80 .a80）を組み立てて file.bin を作る
                              --org N  開始番地（ファイルに org があればそちら）  -Dname=値  定数を決める  -Ipath  INCLUDE を探す所
     hlc file.bin --dis     機械語を ZMA の書き方で逆アセンブル（コメントに番地と機械語）
                              --org N（.rom は 0x4000、それ以外は 0）  --db 始め-終わり  その範囲は命令でなく defb にする
     hlc file.rom --dis --ann a.hla   注釈（ラベル・コメント・データの形式。書き方は src/ann.ml）つきで逆アセンブル
                              --asm  アセンブルし直せる ZMA の書き方で出す（コメントに番地と機械語）。飛び先などには L+番地の
                                     ラベルを付ける（--no-auto でやめる。--ann がなくても使える）
                              --mapper ascii8|ascii16|sega  バンクのある ROM（注釈の mapper と同じ）
                              --bank-files  バンクごとに ; --- FILE: bankNN.asm --- の区切りを入れる
                              --from N --count N  ファイルの位置 N から、N バイトだけ出す
                              --reach  到達可能性の解析。入口（注釈の entry と --entry）から制御フローを辿り、
                                     命令・データ・未到達への分類と、競合・未解決の間接分岐を報告する
                              --entry N  --reach の入口を足す（何度でも。注釈の entry と同じ）
                              --truth F  --reach では F（命令開始番地の表）と分類を突き合わせる。
                                     .zma .asm の組み立てでは、命令開始番地の表を F に書く（ground truth）
     hlc extract a.asm a.hla         編集した --asm の出力から注釈（ラベル・コメント・データの形式）を取り出して書く
     hlc rename OLD NEW ファイル...   ラベル名を変える（.hla は label と data の行だけ、ほかはコメントと文字列の外だけ）
     hlc split a.asm src             区切り（; --- FILE: 名前 ---）で src/*.asm と src/main.asm（include の並び）に分ける
     hlc join src a.asm              src/main.asm の include を展開して 1 本に戻す。hlc src/main.asm はそのまま組み立てられる *)

open Hlang

let slurp f =
  try In_channel.with_open_bin f In_channel.input_all
  with Sys_error m -> prerr_endline m; exit 1
let spit f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

(* 注釈の誤りは ファイル:行: 内容 の形で出して終わる *)
let with_ann file f =
  try f () with Ann.Error (ln, m) ->
    if ln > 0 then Printf.eprintf "%s:%d: %s\n" file ln m else Printf.eprintf "%s\n" m;
    exit 1

(* 注釈を扱うコマンド（extract rename split join）。当てはまらなければ false *)
let tool = function
  | [ "extract"; src; hla ] ->
    let old = if Sys.file_exists hla then slurp hla else "" in
    let text = with_ann hla (fun () -> Ann.extract ~old (slurp src)) in
    with_ann hla (fun () -> ignore (Ann.parse text));       (* 取り出した名前などが読めることを確かめてから書く *)
    spit hla text;
    let count w = List.length (List.filter (String.starts_with ~prefix:w) (String.split_on_char '\n' text)) in
    Printf.printf "%s: label %d、comment %d、data %d\n" hla (count "label ") (count "comment ") (count "data ");
    true
  | "rename" :: old :: nw :: (_ :: _ as files) ->
    (* 全部のファイルが通ってから書く *)
    let done_ = List.map (fun f ->
        with_ann f (fun () ->
            let text = slurp f in
            f, if Filename.check_suffix f ".hla" then Ann.rename_ann ~old ~nw text
            else Ann.rename_source ~old ~nw text)) files in
    List.iter (fun (f, (text, n)) -> if n > 0 then (spit f text; Printf.printf "%s: %d か所\n" f n)) done_;
    if List.for_all (fun (_, (_, n)) -> n = 0) done_ then (Printf.eprintf "%s は見つかりません\n" old; exit 1);
    true
  | [ "split"; src; dir ] ->
    let main, parts = with_ann src (fun () -> Ann.split (slurp src)) in
    if not (Sys.file_exists dir) then Sys.mkdir dir 0o755;
    spit (Filename.concat dir "main.asm") main;
    List.iter (fun (n, body) -> spit (Filename.concat dir n) body) parts;
    Printf.printf "%s: main.asm と %d ファイルに分けました\n" dir (List.length parts);
    true
  | [ "join"; dir; out ] ->
    let main = Filename.concat dir "main.asm" in
    let text = with_ann main (fun () -> Ann.join ~read:(fun n -> slurp (Filename.concat dir n)) (slurp main)) in
    spit out text;
    Printf.printf "%s: %s を結合しました\n" out dir;
    true
  | _ -> false

let () =
  if tool (List.tl (Array.to_list Sys.argv)) then exit 0;
  let file = ref "" and mode = ref "rom" and opt = ref true and target = ref msx in
  let org = ref None and data = ref [] and defs = ref [] and incs = ref [] in
  let dis = ref false and ann = ref None and mapper = ref None and auto = ref true and bank_files = ref false in
  let from = ref None and count = ref None in
  let reach = ref false and entries = ref [] and truth = ref None in
  let rec args = function
    | [] -> ()
    | "-O0" :: r -> opt := false; args r
    | "-sms" :: r -> target := sms; args r
    | "-r800" :: r -> Alloc.r800 := true; Z80.r800 := true; args r
    | "--org" :: v :: r -> org := Some (int_of_string v); args r
    | "--dis" :: r -> dis := true; args r
    | "--reach" :: r -> reach := true; args r
    | "--entry" :: v :: r -> entries := (None, int_of_string v) :: !entries; args r
    | "--truth" :: v :: r -> truth := Some v; args r
    | "--ann" :: v :: r -> ann := Some v; args r
    | "--mapper" :: v :: r -> mapper := Some v; args r
    | "--no-auto" :: r -> auto := false; args r
    | "--bank-files" :: r -> bank_files := true; args r
    | "--from" :: v :: r -> from := Some (int_of_string v); args r
    | "--count" :: v :: r -> count := Some (int_of_string v); args r
    | "--db" :: v :: r -> Scanf.sscanf v "%i-%i" (fun a b -> data := (a, b) :: !data); args r
    | a :: r when String.starts_with ~prefix:"-D" a ->
      Scanf.sscanf (String.sub a 2 (String.length a - 2)) "%[^=]=%i" (fun k v -> defs := (k, v) :: !defs); args r
    | a :: r when String.starts_with ~prefix:"-I" a -> incs := String.sub a 2 (String.length a - 2) :: !incs; args r
    | a :: r when String.length a > 2 && String.sub a 0 2 = "--" -> mode := String.sub a 2 (String.length a - 2); args r
    | a :: r -> file := a; args r
  in
  args (List.tl (Array.to_list Sys.argv));
  if !file = "" then (prerr_endline "使い方: hlc file.hl [--asm|--ir|--list|--run]"; exit 2);
  (* import "x.hl" は、元のファイルの隣、その隣の lib/、環境変数 HLANG_LIB の順に探す *)
  let dir = Filename.dirname !file in
  let read f =
    let dirs = [ dir; Filename.concat dir "lib"; Filename.concat (Filename.concat dir Filename.parent_dir_name) "lib" ]
               @ Option.to_list (Sys.getenv_opt "HLANG_LIB") in
    match List.find_opt Sys.file_exists (List.map (fun d -> Filename.concat d f) dirs) with
    | Some p -> slurp p
    | None -> raise (Ast.Error (0, "import するファイルがない: " ^ f))
  in
  let ext = String.lowercase_ascii (Filename.extension !file) in
  let fail line msg = Printf.eprintf "%s%s\n" (if line > 0 then Printf.sprintf "%s:%d: " !file line else "") msg; exit 1 in
  if !dis then begin
    let bin = slurp !file in
    let default_org = if ext = ".rom" then 0x4000 else 0 in
    let asm = !mode = "asm" in
    if !reach then begin
      let name = Option.value !ann ~default:"" in
      let truth_addrs = Option.map (fun f ->
          List.filter_map (fun s ->
              let s = String.trim s in
              if s = "" || s.[0] = '#' then None
              else int_of_string_opt (if String.starts_with ~prefix:"0x" s then s else "0x" ^ s))
            (String.split_on_char '\n' (slurp f))) !truth in
      let lines = with_ann name (fun () ->
          let t = match !ann with Some f -> Ann.parse (slurp f) | None -> Ann.empty in
          Reach.run t ?org:!org ?mapper:!mapper ~default_org ~data:!data ~entries:!entries ~truth:truth_addrs bin) in
      List.iter print_endline lines;
      exit 0
    end;
    if !ann = None && !mapper = None && !from = None && !count = None && !auto && not !bank_files && not asm then
      print_string (Dis.zma ~org:(Option.value !org ~default:default_org) ~data:!data bin)
    else begin
      let name = Option.value !ann ~default:"" in
      let lines, warns = with_ann name (fun () ->
          let t = match !ann with Some f -> Ann.parse (slurp f) | None -> Ann.empty in
          let from = Option.value !from ~default:0 in
          Ann.run t ~asm ~auto:!auto ~bank_files:!bank_files ?org:!org ?mapper:!mapper ~default_org ~data:!data
            ~from ?stop:(Option.map (fun c -> from + c) !count) bin) in
      List.iter print_endline lines;
      List.iter (fun w -> Printf.eprintf "警告: %s\n" w) warns
    end;
    exit 0
  end;
  if List.mem ext [ ".zma"; ".asm"; ".z80"; ".a80" ] then begin
    let dirs = Filename.dirname !file :: List.rev !incs in
    let rd f =
      match List.find_opt Sys.file_exists (List.map (fun d -> Filename.concat d f) dirs) with
      | Some p -> slurp p
      | None -> raise (Asm.Error ("ファイルがない: " ^ f))
    in
    let starts = ref [] in
    match Zma.assemble ?org:!org ~read:rd ~defs:!defs ~starts (slurp !file) with
    | exception Asm.Error m -> fail 0 m
    | org, bin, _ ->
      (match !truth with
       | Some f ->
         spit f (String.concat "" (List.map (Printf.sprintf "%04x\n") (List.sort_uniq compare !starts)));
         Printf.printf "%s: 命令の開始 %d 件\n" f (List.length !starts)
       | None -> ());
      let out = Filename.remove_extension !file ^ ".bin" in
      let oc = open_out_bin out in
      output_string oc bin;
      close_out oc;
      Printf.printf "%s: %d バイト（番地 0x%x から）\n" out (String.length bin) org;
      exit 0
  end;
  match compile ~target:!target ~opt:!opt ~read (slurp !file) with
  | exception Ast.Error (line, msg) ->
    let f, line = where line in
    Printf.eprintf "%s:%d: %s\n" (if f = "" then !file else f) line msg;
    exit 1
  | r ->
    (match !mode with
     | "asm" -> print_string (Asm.listing r.asm)
     | "zma" -> Printf.printf "    org 0x%x\n%s" r.org (Asm.listing ~z:true r.asm)
     | "ir" -> List.iter (fun f -> print_string (Ir.show f); print_newline ()) r.ir
     | "list" -> print_string (Dis.listing ~org:r.org r.bin)
     | "syms" ->
       List.iter (fun (l, a) -> Printf.printf "%04x %s\n" a l) (List.sort (fun (_, a) (_, b) -> compare a b) r.syms)
     | "report" ->
       let up = String.uppercase_ascii in
       let home h = if Gen.is_mem h then "メモリ" else up h in
       Printf.printf "ROM %d バイト、RAM %d バイト\n\n" (String.length r.bin)
         (List.fold_left (fun n (_, k) -> n + k) 0 !Alloc.ram);
       List.iter
         (fun (row : Alloc.row) ->
           let f = row.fn in
           let pool = List.find_opt (fun (t, _, _) -> t = f.name) r.prog.pools in
           Printf.printf "%s %s: %d バイト\n" (if f.task then "task" else "fn") f.name row.bytes;
           if f.ps <> [] && not f.task then
             Printf.printf "  引数: %s\n"
               (String.concat ", " (List.map2 (fun (p, _) h -> Filename.remove_extension p ^ " = " ^ home h) f.ps row.homes));
           (match pool with
            | Some (_, n, size) ->
              Printf.printf "  フレーム: %d バイト × %d 個（フレームの番地は %s で持つ）\n" size n
                (home (List.hd row.homes))
            | None -> ());
           if not f.task then Printf.printf "  壊すレジスタ: %s\n" (String.concat " " (List.map up row.clobbers));
           Printf.printf "  %s: %s\n" (if f.task then "再開から次の中断まで" else "時間の上限")
             (match row.time with
              | Report.Known (t, false) -> Printf.sprintf "%d T" t
              | Report.Known (t, true) -> Printf.sprintf "%d T + 外の関数の時間" t
              | Report.Unknown -> "不明（終わりの決まらないループか、上限の分からない呼び出しがある）"))
         !Alloc.report;
       Printf.printf "\nRAM の使い道:\n";
       List.iter (fun (x, k) -> Printf.printf "  %-24s %d バイト\n" x k) !Alloc.ram
     | "run" ->
       let s = run r ~ext:(fun name args ->
         (match name, args with
          | "chput", [ c ] -> print_char (Char.chr c)
          | _ -> ());
         0)
       in
       Printf.printf "\n[%d T ステート, %d バイト]\n" s.t (String.length r.bin)
     | _ ->
       let out = Filename.remove_extension !file ^ (if !target == sms then ".sms" else ".rom") in
       let oc = open_out_bin out in
       output_string oc (rom r);
       close_out oc;
       Printf.printf "%s: %d バイト\n" out (String.length r.bin))
