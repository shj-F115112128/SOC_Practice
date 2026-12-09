-- AXI4 Slave 記憶體模型（只用於模擬，代替 DDR）
--   資料寬 64 bit；位址以 byte 計，word index = addr / 8
--   讀取：AR 交握後等 RD_LAT clk 才送第一個 beat；beat 之間依 GAP_PCT % 機率插入空拍；一次處理一個讀取 burst
--   寫入：AW 交握後接收 W beat（依 WSTRB 寫入），收完 WLAST 後等 WR_LAT clk 回 BRESP；一次處理一個寫入 burst
--         WGAP_PCT % 機率在 W beat 之間插入 wready = 0（另一組亂數，不影響讀取端）
--   讀取與寫入各自獨立，可同時進行（AXI 讀、寫 channel 本來就分開）
--   DDR 更新：REFRESH = true 時，每 REF_PERIOD clk 有 REF_BUSY clk 不送 R beat、不收 W beat
--   初始內容：INIT_FILE 不為空時從檔案載入（每行「word index、16 位十六進位值」），
--             否則 INIT_PATTERN = true 時 mem(i) = i，再否則全 0
--   交握判斷都用「上一拍送出的 valid / ready」（VHDL-2008 可讀 out port）
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use std.textio.all;

entity axi_mem_bfm is
  generic (
    WORDS        : positive := 65536;
    RD_LAT       : natural  := 24;
    WR_LAT       : natural  := 8;
    GAP_PCT      : natural  := 0;
    WGAP_PCT     : natural  := 0;
    REFRESH      : boolean  := true;
    REF_PERIOD   : positive := 1161;    -- 7.74 us @ 150 MHz
    REF_BUSY     : positive := 45;      -- 300 ns
    INIT_FILE    : string   := "";
    INIT_PATTERN : boolean  := true;
    SEED         : positive := 5
  );
  port (
    clk       : in  std_logic;
    -- 讀取
    s_araddr  : in  std_logic_vector(31 downto 0);
    s_arlen   : in  std_logic_vector(7 downto 0);
    s_arvalid : in  std_logic;
    s_arready : out std_logic := '0';
    s_rdata   : out std_logic_vector(63 downto 0) := (others => '0');
    s_rresp   : out std_logic_vector(1 downto 0) := "00";
    s_rlast   : out std_logic := '0';
    s_rvalid  : out std_logic := '0';
    s_rready  : in  std_logic;
    -- 寫入
    s_awaddr  : in  std_logic_vector(31 downto 0) := (others => '0');
    s_awlen   : in  std_logic_vector(7 downto 0)  := (others => '0');
    s_awvalid : in  std_logic := '0';
    s_awready : out std_logic := '0';
    s_wdata   : in  std_logic_vector(63 downto 0) := (others => '0');
    s_wstrb   : in  std_logic_vector(7 downto 0)  := (others => '1');
    s_wlast   : in  std_logic := '0';
    s_wvalid  : in  std_logic := '0';
    s_wready  : out std_logic := '0';
    s_bresp   : out std_logic_vector(1 downto 0) := "00";
    s_bvalid  : out std_logic := '0';
    s_bready  : in  std_logic := '1';
    -- 監控
    refresh_busy : out std_logic := '0';
    wlast_err    : out std_logic := '0'      -- WLAST 位置與 AWLEN 不符
  );
end entity;

architecture sim of axi_mem_bfm is
  type word_arr is array (0 to WORDS-1) of std_logic_vector(63 downto 0);
begin
  process
    type rd_state_t is (R_IDLE, R_WAIT, R_BEAT);
    type wr_state_t is (W_IDLE, W_DATA, W_LAT, W_RESP);
    variable mem   : word_arr;
    variable rs    : rd_state_t := R_IDLE;
    variable ws    : wr_state_t := W_IDLE;
    variable raddr, rleft, rcnt : natural := 0;
    variable waddr, wleft, wcnt : natural := 0;
    variable tick  : natural := 0;
    variable inref : boolean;
    variable s1, s2 : positive := SEED;
    variable s3, s4 : positive := SEED + 100;
    variable rnd, wrnd : real;
    variable wgap  : boolean;
    variable w     : std_logic_vector(63 downto 0);
    file f         : text;
    variable l     : line;
    variable idx   : integer;
    variable hv    : std_logic_vector(63 downto 0);
  begin
    -- 初始內容
    for i in 0 to WORDS-1 loop
      if INIT_PATTERN then mem(i) := std_logic_vector(to_unsigned(i, 64)); else mem(i) := (others => '0'); end if;
    end loop;
    if INIT_FILE /= "" then
      file_open(f, INIT_FILE, read_mode);
      while not endfile(f) loop
        readline(f, l);
        read(l, idx);
        hread(l, hv);
        mem(idx) := hv;
      end loop;
      file_close(f);
    end if;
    s_arready <= '1';
    s_awready <= '1';

    loop
      wait until rising_edge(clk);
      tick  := tick + 1;
      inref := REFRESH and (tick mod REF_PERIOD) < REF_BUSY;
      if inref then refresh_busy <= '1'; else refresh_busy <= '0'; end if;

      ------------------------------------------------ 讀取
      case rs is
        when R_IDLE =>
          if s_arvalid = '1' and s_arready = '1' then
            raddr := to_integer(unsigned(s_araddr)) / 8;
            rleft := to_integer(unsigned(s_arlen)) + 1;
            rcnt  := RD_LAT;
            s_arready <= '0';
            rs := R_WAIT;
          end if;
        when R_WAIT =>
          if rcnt <= 1 then rs := R_BEAT; else rcnt := rcnt - 1; end if;
        when R_BEAT =>
          if s_rvalid = '1' and s_rready = '1' then        -- 這一拍的 beat 被收下
            raddr := raddr + 1;
            rleft := rleft - 1;
          end if;
          if rleft = 0 then
            s_rvalid <= '0'; s_rlast <= '0';
            s_arready <= '1';
            rs := R_IDLE;
          elsif s_rvalid = '1' and s_rready = '0' then     -- 沒被收下：保持不變（AXI 規定 valid 不能撤回）
            null;
          else
            uniform(s1, s2, rnd);
            if inref or rnd * 100.0 < real(GAP_PCT) then
              s_rvalid <= '0'; s_rlast <= '0';
            else
              s_rvalid <= '1';
              s_rdata  <= mem(raddr);
              if rleft = 1 then s_rlast <= '1'; else s_rlast <= '0'; end if;
            end if;
          end if;
      end case;

      ------------------------------------------------ 寫入
      wgap := false;
      if WGAP_PCT > 0 then
        uniform(s3, s4, wrnd);
        wgap := wrnd * 100.0 < real(WGAP_PCT);
      end if;
      case ws is
        when W_IDLE =>
          if s_awvalid = '1' and s_awready = '1' then
            waddr := to_integer(unsigned(s_awaddr)) / 8;
            wleft := to_integer(unsigned(s_awlen)) + 1;
            s_awready <= '0';
            ws := W_DATA;
          end if;
          if ws = W_DATA and not inref and not wgap then s_wready <= '1'; else s_wready <= '0'; end if;
        when W_DATA =>
          if s_wvalid = '1' and s_wready = '1' then
            w := mem(waddr);
            for b in 0 to 7 loop
              if s_wstrb(b) = '1' then w(8*b+7 downto 8*b) := s_wdata(8*b+7 downto 8*b); end if;
            end loop;
            mem(waddr) := w;
            waddr := waddr + 1;
            wleft := wleft - 1;
            if (s_wlast = '1') /= (wleft = 0) then wlast_err <= '1'; end if;
            if wleft = 0 then
              wcnt := WR_LAT;
              ws := W_LAT;
            end if;
          end if;
          if ws = W_DATA and not inref and not wgap then s_wready <= '1'; else s_wready <= '0'; end if;
        when W_LAT =>
          if wcnt <= 1 then
            s_bvalid <= '1';
            ws := W_RESP;
          else
            wcnt := wcnt - 1;
          end if;
        when W_RESP =>
          if s_bvalid = '1' and s_bready = '1' then
            s_bvalid  <= '0';
            s_awready <= '1';
            ws := W_IDLE;
          end if;
      end case;
    end loop;
  end process;
end architecture;
