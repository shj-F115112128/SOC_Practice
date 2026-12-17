-- stereo_ip 的 AXI4-Lite Slave：控制 / 狀態暫存器、PPA 計數器、中斷
--
--   暫存器（32 bit，位址 = byte offset）：
--     0x00 CTRL         W    bit0 START：寫 1 啟動一張影像（忙碌中忽略）；讀回 0
--     0x04 STATUS       R    bit0 BUSY、bit1 DONE（start 時清除）、bit2 SYNC_ERR、bit3 AXI_ERR、bit4 CFG_ERR
--     0x08 INT_STATUS   R/W1C bit0 DONE、bit1 ERR；寫 1 清除，同一 clk 有新事件時以新事件為準
--     0x0C INT_ENABLE   R/W  bit0 DONE、bit1 ERR
--     0x10 SRC_L        R/W  左圖起始位址（256 B 對齊，bit 7:0 固定為 0）
--     0x14 SRC_R        R/W  右圖起始位址（同上）
--     0x18 DST          R/W  視差圖起始位址（同上）
--     0x1C WIDTH        R/W  bit 10:0
--     0x20 HEIGHT       R/W  bit 10:0
--     0x24 PARAM        R    bit 15:0 = D（視差數）、bit 31:16 = MAX_W（最大寬度）
--     0x28 CYCLES       R    PPA：start 到最後一個寫入 burst 的 B 回應（clk）
--     0x2C RD_BURSTS    R    PPA：AXI4 讀取 burst 數
--     0x30 WR_BURSTS    R    PPA：AXI4 寫入 burst 數
--     0x34 IN_WAIT      R    PPA：輸入階段運算核心沒有收到像素的 clk 數
--     0x38 OUT_BLOCKED  R    PPA：運算核心輸出有資料但下游不收的 clk 數
--     0x3C AGG          R/W  bit 16 AGGR：1 = 9x9 代價聚合；bit 30:24 DLIM：搜尋上限，只比較 d <= DLIM，0 = 不限制
--                            （兩者在 START 時鎖定，忙碌中改寫不影響進行中的影像）
--                            bit 23:20 = 聚合視窗邊長 9（唯讀）、bit 15:0 = AGG_W（代價聚合的最大寬度，唯讀）
--     其他位址讀回 0，寫入無作用；回應一律 OKAY
--   寬高檢查：5 <= WIDTH <= MAX_W（AGG.AGGR = 1 時 <= AGG_W）且 HEIGHT >= 5 才啟動，否則 CFG_ERR = 1 並觸發 ERR 中斷
--   ERR 中斷事件：CFG_ERR、sync_err 或 axi_err 由 0 變 1
--   irq = (INT_STATUS and INT_ENABLE) /= 0，level-high
--   AW 與 W 可以不同 clk 到達；B 回應送出前不執行下一筆寫入
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity stereo_regs is
  generic (
    D     : positive := 128;
    MAX_W : positive := 1280;
    AGG_W : positive := 512
  );
  port (
    clk           : in  std_logic;
    rst           : in  std_logic;
    -- AXI4-Lite Slave
    s_axi_awaddr  : in  std_logic_vector(5 downto 0);
    s_axi_awvalid : in  std_logic;
    s_axi_awready : out std_logic;
    s_axi_wdata   : in  std_logic_vector(31 downto 0);
    s_axi_wstrb   : in  std_logic_vector(3 downto 0);
    s_axi_wvalid  : in  std_logic;
    s_axi_wready  : out std_logic;
    s_axi_bresp   : out std_logic_vector(1 downto 0);
    s_axi_bvalid  : out std_logic;
    s_axi_bready  : in  std_logic;
    s_axi_araddr  : in  std_logic_vector(5 downto 0);
    s_axi_arvalid : in  std_logic;
    s_axi_arready : out std_logic;
    s_axi_rdata   : out std_logic_vector(31 downto 0);
    s_axi_rresp   : out std_logic_vector(1 downto 0);
    s_axi_rvalid  : out std_logic;
    s_axi_rready  : in  std_logic;
    -- 給 stereo_ip
    start         : out std_logic;              -- 1 clk
    src_l         : out unsigned(31 downto 0);
    src_r         : out unsigned(31 downto 0);
    dst           : out unsigned(31 downto 0);
    width         : out unsigned(10 downto 0);
    height        : out unsigned(10 downto 0);
    aggr          : out std_logic;              -- AGG.AGGR（stereo_core 在 start 時鎖定）
    dlim          : out unsigned(6 downto 0);   -- AGG.DLIM（同上）
    -- 來自 stereo_ip
    busy          : in  std_logic;
    done          : in  std_logic;              -- 1 clk：整張影像完成（最後一個 B 回應）
    sync_err      : in  std_logic;              -- 黏住
    axi_err       : in  std_logic;              -- 黏住
    ppa_cycles    : in  unsigned(31 downto 0);
    ppa_rd_bursts : in  unsigned(31 downto 0);
    ppa_wr_bursts : in  unsigned(31 downto 0);
    ppa_in_wait   : in  unsigned(31 downto 0);
    ppa_out_blk   : in  unsigned(31 downto 0);
    irq           : out std_logic
  );
end entity;

architecture rtl of stereo_regs is
  constant A_CTRL    : natural := 16#00# / 4;
  constant A_STATUS  : natural := 16#04# / 4;
  constant A_INTSTAT : natural := 16#08# / 4;
  constant A_INTEN   : natural := 16#0C# / 4;
  constant A_SRC_L   : natural := 16#10# / 4;
  constant A_SRC_R   : natural := 16#14# / 4;
  constant A_DST     : natural := 16#18# / 4;
  constant A_WIDTH   : natural := 16#1C# / 4;
  constant A_HEIGHT  : natural := 16#20# / 4;
  constant A_PARAM   : natural := 16#24# / 4;
  constant A_CYCLES  : natural := 16#28# / 4;
  constant A_RDB     : natural := 16#2C# / 4;
  constant A_WRB     : natural := 16#30# / 4;
  constant A_INWAIT  : natural := 16#34# / 4;
  constant A_OUTBLK  : natural := 16#38# / 4;
  constant A_AGG     : natural := 16#3C# / 4;

  -- 依 WSTRB 合併寫入資料
  function merge(old : std_logic_vector(31 downto 0); new_d : std_logic_vector(31 downto 0);
                 strb : std_logic_vector(3 downto 0)) return std_logic_vector is
    variable r : std_logic_vector(31 downto 0) := old;
  begin
    for b in 0 to 3 loop
      if strb(b) = '1' then r(8*b+7 downto 8*b) := new_d(8*b+7 downto 8*b); end if;
    end loop;
    return r;
  end function;

  -- 暫存器
  signal r_src_l, r_src_r, r_dst : std_logic_vector(31 downto 0) := (others => '0');
  signal r_width, r_height       : std_logic_vector(31 downto 0) := (others => '0');
  signal r_inten                 : std_logic_vector(1 downto 0) := "00";
  signal r_intstat               : std_logic_vector(1 downto 0) := "00";
  signal r_done, r_cfg_err       : std_logic := '0';
  signal r_aggr                  : std_logic := '0';
  signal r_dlim                  : std_logic_vector(6 downto 0) := (others => '0');
  signal start_i                 : std_logic := '0';
  signal err_d                   : std_logic := '0';   -- sync_err or axi_err 的前一拍

  -- AXI4-Lite 交握
  signal aw_full, w_full, bvalid_i, rvalid_i : std_logic := '0';
  signal aw_addr  : natural range 0 to 15 := 0;
  signal w_data   : std_logic_vector(31 downto 0) := (others => '0');
  signal w_strb   : std_logic_vector(3 downto 0) := (others => '0');
  signal rdata_i  : std_logic_vector(31 downto 0) := (others => '0');
  signal do_write : std_logic;
  signal irq_i    : std_logic := '0';
begin
  s_axi_awready <= not aw_full;
  s_axi_wready  <= not w_full;
  s_axi_bvalid  <= bvalid_i;
  s_axi_bresp   <= "00";
  s_axi_arready <= not rvalid_i;
  s_axi_rvalid  <= rvalid_i;
  s_axi_rdata   <= rdata_i;
  s_axi_rresp   <= "00";

  do_write <= aw_full and w_full and not bvalid_i;

  start  <= start_i;
  src_l  <= unsigned(r_src_l(31 downto 8)) & x"00";
  src_r  <= unsigned(r_src_r(31 downto 8)) & x"00";
  dst    <= unsigned(r_dst(31 downto 8)) & x"00";
  aggr   <= r_aggr;
  dlim   <= unsigned(r_dlim);
  width  <= unsigned(r_width(10 downto 0));
  height <= unsigned(r_height(10 downto 0));
  irq    <= irq_i;

  -- 寫入通道
  process (clk)
    variable cfg_ok  : boolean;
    variable ev_err  : std_logic;
    variable clr     : std_logic_vector(1 downto 0);
    variable w, h    : natural;
  begin
    if rising_edge(clk) then
      start_i <= '0';
      if rst = '1' then
        aw_full <= '0'; w_full <= '0'; bvalid_i <= '0';
        r_src_l <= (others => '0'); r_src_r <= (others => '0'); r_dst <= (others => '0');
        r_width <= (others => '0'); r_height <= (others => '0');
        r_inten <= "00"; r_intstat <= "00"; r_done <= '0'; r_cfg_err <= '0';
        err_d <= '0'; irq_i <= '0';
      else
        -- AW、W 各自收下
        if aw_full = '0' and s_axi_awvalid = '1' then
          aw_addr <= to_integer(unsigned(s_axi_awaddr(5 downto 2)));
          aw_full <= '1';
        end if;
        if w_full = '0' and s_axi_wvalid = '1' then
          w_data <= s_axi_wdata;
          w_strb <= s_axi_wstrb;
          w_full <= '1';
        end if;
        if bvalid_i = '1' and s_axi_bready = '1' then
          bvalid_i <= '0';
        end if;

        -- 執行寫入
        ev_err := '0';
        clr    := "00";
        if do_write = '1' then
          aw_full  <= '0';
          w_full   <= '0';
          bvalid_i <= '1';
          case aw_addr is
            when A_CTRL =>
              if w_strb(0) = '1' and w_data(0) = '1' and busy = '0' then
                w := to_integer(unsigned(r_width(10 downto 0)));
                h := to_integer(unsigned(r_height(10 downto 0)));
                cfg_ok := w >= 5 and w <= MAX_W and h >= 5 and (r_aggr = '0' or w <= AGG_W);
                if cfg_ok then
                  start_i   <= '1';
                  r_done    <= '0';
                  r_cfg_err <= '0';
                else
                  r_cfg_err <= '1';
                  ev_err    := '1';
                end if;
              end if;
            when A_INTSTAT => if w_strb(0) = '1' then clr := w_data(1 downto 0); end if;
            when A_INTEN   => if w_strb(0) = '1' then r_inten <= w_data(1 downto 0); end if;
            when A_SRC_L   => r_src_l  <= merge(r_src_l,  w_data, w_strb);
            when A_SRC_R   => r_src_r  <= merge(r_src_r,  w_data, w_strb);
            when A_DST     => r_dst    <= merge(r_dst,    w_data, w_strb);
            when A_WIDTH   => r_width  <= merge(r_width,  w_data, w_strb);
            when A_HEIGHT  => r_height <= merge(r_height, w_data, w_strb);
            when A_AGG     => if w_strb(2) = '1' then r_aggr <= w_data(16); end if;
                              if w_strb(3) = '1' then r_dlim <= w_data(30 downto 24); end if;
            when others    => null;
          end case;
        end if;

        -- 狀態與中斷事件
        if done = '1' then r_done <= '1'; end if;
        err_d <= sync_err or axi_err;
        if (sync_err or axi_err) = '1' and err_d = '0' then ev_err := '1'; end if;
        r_intstat(0) <= (r_intstat(0) and not clr(0)) or done;
        r_intstat(1) <= (r_intstat(1) and not clr(1)) or ev_err;
        if ((r_intstat(0) and not clr(0)) or done) = '1' and r_inten(0) = '1' then
          irq_i <= '1';
        elsif ((r_intstat(1) and not clr(1)) or ev_err) = '1' and r_inten(1) = '1' then
          irq_i <= '1';
        else
          irq_i <= '0';
        end if;
      end if;
    end if;
  end process;

  -- 讀取通道：AR 收下的下一個 clk 送出 R
  process (clk)
    variable v : std_logic_vector(31 downto 0);
  begin
    if rising_edge(clk) then
      if rst = '1' then
        rvalid_i <= '0';
      else
        if rvalid_i = '1' and s_axi_rready = '1' then
          rvalid_i <= '0';
        end if;
        if rvalid_i = '0' and s_axi_arvalid = '1' then
          v := (others => '0');
          case to_integer(unsigned(s_axi_araddr(5 downto 2))) is
            when A_STATUS  => v(4 downto 0) := r_cfg_err & axi_err & sync_err & r_done & busy;
            when A_INTSTAT => v(1 downto 0) := r_intstat;
            when A_INTEN   => v(1 downto 0) := r_inten;
            when A_SRC_L   => v := r_src_l(31 downto 8) & x"00";
            when A_SRC_R   => v := r_src_r(31 downto 8) & x"00";
            when A_DST     => v := r_dst(31 downto 8) & x"00";
            when A_WIDTH   => v(10 downto 0) := r_width(10 downto 0);
            when A_HEIGHT  => v(10 downto 0) := r_height(10 downto 0);
            when A_PARAM   => v := std_logic_vector(to_unsigned(MAX_W, 16)) & std_logic_vector(to_unsigned(D, 16));
            when A_CYCLES  => v := std_logic_vector(ppa_cycles);
            when A_RDB     => v := std_logic_vector(ppa_rd_bursts);
            when A_WRB     => v := std_logic_vector(ppa_wr_bursts);
            when A_INWAIT  => v := std_logic_vector(ppa_in_wait);
            when A_OUTBLK  => v := std_logic_vector(ppa_out_blk);
            when A_AGG     => v(30 downto 24) := r_dlim;
                              v(23 downto 20) := x"9";
                              v(16) := r_aggr;
                              v(15 downto 0) := std_logic_vector(to_unsigned(AGG_W, 16));
            when others    => null;             -- CTRL 與未定義位址讀回 0
          end case;
          rdata_i  <= v;
          rvalid_i <= '1';
        end if;
      end if;
    end if;
  end process;
end architecture;
