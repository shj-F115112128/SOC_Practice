-- stereo_core 整張影像測試
--   IN_FILE：第一行 W H，之後 W*H 行「L R」；EXP_FILE：W*H 行期待視差（Python golden model 產生）
--   STALL = true 時，輸入端隨機空拍、輸出端隨機不收（out_ready = 0），測試握手與 FIFO
--   AGGR = true 時開啟 9x9 代價聚合（EXP_FILE 用 stream --aggr 產生）；DLIM = 搜尋上限（stream --dlim N），0 = 不限制
--   介面為 AXI4-Stream：輸入送 tuser（第一個像素）、tlast（每列最後一個像素）
--   檢查：每個輸出與期待值相同、輸出 tuser / tlast 位置正確、輸出個數 = W*H、done 在最後一個輸出後出現、sync_err = 0
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;
use std.env.all;

entity tb_stereo_core is
  generic (
    D        : positive := 16;
    IN_FILE  : string   := "vectors/tsukuba_in.txt";
    EXP_FILE : string   := "vectors/tsukuba_d16_exp.txt";
    STALL    : boolean  := true;
    AGGR     : boolean  := false;
    DLIM     : natural  := 0;
    UNIQ     : natural  := 0;       -- 唯一性檢查（EXP_FILE 用 stream --uniq U 產生）
    TEX      : natural  := 0;       -- 低紋理門檻（EXP_FILE 用 stream --tex T 產生）
    LR       : boolean  := false    -- 左右一致性檢查（EXP_FILE 用 stream --lr 產生）
  );
end entity;

architecture sim of tb_stereo_core is
  constant T : time := 10 ns;
  signal clk       : std_logic := '0';
  signal rst       : std_logic := '1';
  signal start     : std_logic := '0';
  signal width     : unsigned(10 downto 0) := (others => '0');
  signal height    : unsigned(10 downto 0) := (others => '0');
  signal busy      : std_logic;
  signal done      : std_logic;
  signal in_valid  : std_logic := '0';
  signal in_ready  : std_logic;
  signal in_l      : std_logic_vector(7 downto 0) := (others => '0');
  signal in_r      : std_logic_vector(7 downto 0) := (others => '0');
  signal out_valid : std_logic;
  signal out_ready : std_logic := '0';
  signal out_disp  : std_logic_vector(7 downto 0);
  signal in_tuser, in_tlast   : std_logic := '0';
  signal out_tuser, out_tlast : std_logic;
  signal in_tdata  : std_logic_vector(15 downto 0);
  signal sync_err  : std_logic;
  signal aggr_s    : std_logic;
  signal lr_s      : std_logic;

  signal n_pix     : natural := 0;
  signal hdr_ok    : boolean := false;
  signal cyc       : natural := 0;
begin
  clk <= not clk after T / 2;

  dut : entity work.stereo_core
    generic map (D => D, MAX_W => 1280)
    port map (clk, rst, start, width, height, aggr_s, to_unsigned(DLIM, 7), to_unsigned(UNIQ, 6), to_unsigned(TEX, 12), lr_s, busy, done, sync_err,
              in_valid, in_ready, in_tdata, in_tuser, in_tlast,
              out_valid, out_ready, out_disp, out_tuser, out_tlast);
  in_tdata <= in_r & in_l;
  aggr_s   <= '1' when AGGR else '0';
  lr_s     <= '1' when LR else '0';

  -- 輸入端
  drive : process
    file f       : text open read_mode is IN_FILE;
    variable l   : line;
    variable w, h, vl, vr : integer;
    variable k : natural := 0;
    variable s1, s2 : positive := 7;
    variable rnd : real;
  begin
    readline(f, l); read(l, w); read(l, h);
    width <= to_unsigned(w, 11); height <= to_unsigned(h, 11);
    n_pix <= w * h; hdr_ok <= true;
    wait for 5 * T; wait until rising_edge(clk);
    rst <= '0';
    wait until rising_edge(clk);
    start <= '1';
    wait until rising_edge(clk);
    start <= '0';
    while not endfile(f) loop
      readline(f, l); read(l, vl); read(l, vr);
      in_l <= std_logic_vector(to_unsigned(vl, 8));
      in_r <= std_logic_vector(to_unsigned(vr, 8));
      if k = 0 then in_tuser <= '1'; else in_tuser <= '0'; end if;
      if k mod w = w - 1 then in_tlast <= '1'; else in_tlast <= '0'; end if;
      k := k + 1;
      loop                                   -- 隨機空拍
        uniform(s1, s2, rnd);
        exit when not STALL or rnd < 0.8;
        in_valid <= '0';
        wait until rising_edge(clk);
      end loop;
      in_valid <= '1';
      loop
        wait until rising_edge(clk);
        exit when in_ready = '1';
      end loop;
    end loop;
    in_valid <= '0';
    wait;
  end process;

  -- 輸出端：隨機 back-pressure
  bp : process
    variable s1, s2 : positive := 11;
    variable rnd : real;
  begin
    wait until rising_edge(clk);
    uniform(s1, s2, rnd);
    if not STALL or rnd < 0.7 then out_ready <= '1'; else out_ready <= '0'; end if;
  end process;

  -- 檢查
  check : process
    file f       : text open read_mode is EXP_FILE;
    variable l   : line;
    variable e   : integer;
    variable k, errs : natural := 0;
    variable t0  : natural := 0;
  begin
    wait until hdr_ok;
    wait until start = '1';
    t0 := cyc;
    loop
      wait until rising_edge(clk);
      if out_valid = '1' and out_ready = '1' then
        readline(f, l); read(l, e);
        if to_integer(unsigned(out_disp)) /= e then
          errs := errs + 1;
          if errs <= 10 then
            report "MISMATCH pixel " & integer'image(k) & " (x=" & integer'image(k mod to_integer(width))
                   & ", y=" & integer'image(k / to_integer(width)) & ") got "
                   & integer'image(to_integer(unsigned(out_disp))) & " exp " & integer'image(e) severity error;
          end if;
        end if;
        if (out_tuser = '1') /= (k = 0) or (out_tlast = '1') /= (k mod to_integer(width) = to_integer(width) - 1) then
          errs := errs + 1;
          if errs <= 10 then report "tuser/tlast wrong at pixel " & integer'image(k) severity error; end if;
        end if;
        k := k + 1;
        if k = n_pix then
          wait until rising_edge(clk);       -- done 在最後一個輸出的下一個 clk 出現
          if sync_err /= '0' then
            report "sync_err asserted" severity error;
            errs := errs + 1;
          end if;
          if done /= '1' then
            report "done not asserted after last pixel" severity error;
            errs := errs + 1;
          end if;
          exit;
        end if;
      end if;
      if cyc - t0 > 20 * n_pix + 10000 then
        report "TIMEOUT after " & integer'image(k) & " pixels" severity error;
        errs := errs + 1;
        exit;
      end if;
    end loop;
    if errs = 0 then
      report "tb_stereo_core D=" & integer'image(D) & " PASS: " & integer'image(k) & " pixels, "
             & integer'image(cyc - t0) & " clk";
    else
      report "tb_stereo_core D=" & integer'image(D) & " FAIL: " & integer'image(errs) & " errors" severity error;
    end if;
    finish;
  end process;

  process (clk)
  begin
    if rising_edge(clk) then cyc <= cyc + 1; end if;
  end process;
end architecture;
