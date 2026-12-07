(* hlcc: C（SDCC の書き方のサブセット）を hlang のバックエンドでコンパイルする。
     hlcc main.c App.c ...       main.rom を作る（ファイルはまとめて 1 つのプログラムになる）
     --asm  --list  --syms  --run   hlc と同じ
     -Ipath   #include "..." を探す所を足す
     -DNAME, -DNAME=値   #define と同じ（値を省くと 1）
     -O0      最適化しない
     -sms     セガ・マスターシステムの ROM（.sms）
     -r800    掛け算に R800 の命令（mulub、muluw）を使う。Z80 では動かない
     -com     MSX-DOS の .COM（0x100 から）。stdio.h の printf などが使える
     -megarom メガロム（ASCII8）。プログラムは 24KB、必要なら 32KB。残りは -bank のデータバンク
     -bank f  メガロムのデータのバンク（8KB ごと）として、ファイル f を ROM の後ろに足す。初めのものが 3 番
     -org a   番地 a から置く素のバイナリ（.bin）。ヘッダはなく、start は変数を整えて main を呼び、ret で戻る。
              ほかのプログラムから読み込んで、--syms の番地で関数を呼ぶ形（例: ゲームに足す描画）
     -ram a   変数を置く番地（既定は 0xe000。-org と使う）
   #include "msx.hl" のように .hl を取り込むと、hlang のライブラリの関数を C から呼べる。 *)

open Hlang

let () =
  let files = ref [] and mode = ref "rom" and opt = ref true and target = ref msx and incs = ref [] and banks = ref [] in
  let raw = ref false in
  let rec args = function
    | [] -> ()
    | "-O0" :: r -> opt := false; args r
    | "-sms" :: r -> target := sms; args r
    | "-r800" :: r -> Alloc.r800 := true; Z80.r800 := true; args r
    | "-com" :: r -> target := com; args r
    | "-megarom" :: r -> target := msx8; args r
    | "-bank" :: f :: r -> banks := !banks @ [ f ]; args r
    | "-org" :: a :: r ->
      raw := true;
      target := { !target with org = int_of_string a; head = []; exit = Asm.[ Ins ("ret", []) ]; calslt = false };
      args r
    | "-ram" :: a :: r -> target := { !target with ram = int_of_string a }; args r
    | a :: r when String.starts_with ~prefix:"-D" a ->
      let d = String.sub a 2 (String.length a - 2) in
      (match String.index_opt d '=' with
       | Some i -> Cpp.defs := !Cpp.defs @ [ String.sub d 0 i, String.sub d (i + 1) (String.length d - i - 1) ]
       | None -> Cpp.defs := !Cpp.defs @ [ d, "1" ]);
      args r
    | a :: r when String.starts_with ~prefix:"-I" a -> incs := !incs @ [ String.sub a 2 (String.length a - 2) ]; args r
    | a :: r when String.starts_with ~prefix:"--" a -> mode := String.sub a 2 (String.length a - 2); args r
    | a :: r -> files := !files @ [ a ]; args r
  in
  args (List.tl (Array.to_list Sys.argv));
  if !files = [] then (prerr_endline "使い方: hlcc file.c ... [-Ipath] [-DNAME[=値]] [-O0] [-sms] [-com] [-r800] [-megarom [-bank f ...]] [-org a [-ram a]] [--asm|--list|--syms|--run]"; exit 2);
  let slurp f =
    let ic = open_in_bin f in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic;
    s
  in
  let read p = if Sys.file_exists p && not (Sys.is_directory p) then Some (slurp p) else None in
  (* .hl は hlc と同じく、最初のファイルの隣、その隣の lib/、環境変数 HLANG_LIB の順に探す *)
  let dir = Filename.dirname (List.hd !files) in
  let hl_read f =
    let dirs = [ dir; Filename.concat dir "lib"; Filename.concat (Filename.concat dir Filename.parent_dir_name) "lib"; Filename.concat (Filename.concat dir (Filename.concat Filename.parent_dir_name Filename.parent_dir_name)) "lib" ]
               @ !incs @ Option.to_list (Sys.getenv_opt "HLANG_LIB") in
    match List.find_opt Sys.file_exists (List.map (fun d -> Filename.concat d f) dirs) with
    | Some p -> slurp p
    | None -> raise (Ast.Error (0, "取り込む hlang のファイルがない: " ^ f))
  in
  match compile_c ~target:!target ~opt:!opt ~read ~hl_read ~incs:!incs !files with
  | exception Ast.Error (line, msg) ->
    let f, l = where line in
    if f = "" then Printf.eprintf "%s\n" msg else Printf.eprintf "%s:%d: %s\n" f l msg;
    exit 1
  | r ->
    (match !mode with
     | "asm" -> print_string (Asm.listing r.asm)
     | "list" -> print_string (Dis.listing ~org:r.org r.bin)
     | "syms" -> List.iter (fun (l, a) -> Printf.printf "%04x %s\n" a l) (List.sort (fun (_, a) (_, b) -> compare a b) r.syms)
     | "run" ->
       let s = run r ~ext:(fun name args -> (match name, args with "chput", [ c ] -> print_char (Char.chr c) | _ -> ()); 0) in
       Printf.printf "\n[%d T ステート, %d バイト]\n" s.t (String.length r.bin)
     | "rom" when !raw ->
       let out = Filename.remove_extension (List.hd !files) ^ ".bin" in
       let oc = open_out_bin out in
       output_string oc r.bin;
       close_out oc;
       Printf.printf "%s: %d バイト（0x%04x〜0x%04x）\n" out (String.length r.bin) r.org (r.org + String.length r.bin - 1)
     | "rom" ->
       let out = Filename.remove_extension (List.hd !files) ^ (if !target == sms then ".sms" else if !target == com then ".com" else ".rom") in
       let img = try rom r with Ast.Error (_, m) -> prerr_endline m; exit 1 in
       (* メガロムは、データのバンクを 8KB ごとに足し、全体を 2 のべき乗の大きさにする *)
       let img =
         if !target != msx8 then img
         else begin
           let pad n s = let k = String.length s land (n - 1) in if k = 0 then s else s ^ String.make (n - k) '\xff' in
           let img = List.fold_left (fun img f -> img ^ pad 0x2000 (slurp f)) img !banks in
           let rec p2 n = if n >= String.length img then n else p2 (2 * n) in
           img ^ String.make (p2 0x8000 - String.length img) '\xff'
         end
       in
       let oc = open_out_bin out in
       output_string oc img;
       close_out oc;
       Printf.printf "%s: %d バイト\n" out (String.length r.bin)
     | m -> Printf.eprintf "知らない指定: --%s\n" m; exit 2)
