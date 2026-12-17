-- stereo_ip 頂層：AXI4-Lite 控制 + AXI4 Master 讀寫 DDR + 立體視覺運算核心
--
--   資料流：
--     ddr_reader（左右輪流讀 DDR）→ PingPong L、PingPong R → unpack（1 word → 8 對左右像素，AXI4-Stream）
--     → stereo_core（AGG.AGGR = 1 時含 9x9 代價聚合）→ pack（8 個視差 → 1 word）→ PingPong 輸出 → ddr_writer（寫回 DDR）
--   DDR 中的影像以 raster 順序連續存放，1 word = 64 bit = 8 個像素，第一個像素在最低 byte；
--     最後一個 word 不足 8 個像素時，讀進來的多餘 byte 丟棄，寫出去的只寫有效 byte（WSTRB）
--   控制：CPU 經 stereo_regs 寫位址、寬高後寫 START；start 同一個 clk 清除三顆 PingPong，並啟動讀取端、寫入端、運算核心
--     busy 從 start 到最後一個寫入 burst 的 B 回應；done（1 clk）送回 stereo_regs 產生中斷
--   PPA 計數器（start 時清除）：
--     CYCLES      busy 期間的 clk 數
--     IN_WAIT     輸入階段（start 之後到最後一個像素被運算核心收下）中，運算核心沒有收到像素的 clk 數
--     OUT_BLOCKED 運算核心有輸出但 pack 不收（輸出 PingPong 滿）的 clk 數
--     RD_BURSTS、WR_BURSTS 由 ddr_reader、ddr_writer 計數
--   AXI_ERR：RRESP 或 BRESP 不是 OKAY（黏住，start 時清除）
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity stereo_ip is
  generic (
    D     : positive := 128;    -- 視差數
    MAX_W : positive := 1280;   -- 最大寬度
    AGG_W : positive := 512;    -- 代價聚合的最大寬度（2 的次方）
    BANK  : positive := 32      -- PingPong bank = AXI burst 長度（word）
  );
  port (
    aclk          : in  std_logic;
    aresetn       : in  std_logic;
    -- AXI4-Lite Slave（控制）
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
    -- AXI4 Master（DDR，64 bit）
    m_axi_araddr  : out std_logic_vector(31 downto 0);
    m_axi_arlen   : out std_logic_vector(7 downto 0);
    m_axi_arsize  : out std_logic_vector(2 downto 0);
    m_axi_arburst : out std_logic_vector(1 downto 0);
    m_axi_arcache : out std_logic_vector(3 downto 0);
    m_axi_arprot  : out std_logic_vector(2 downto 0);
    m_axi_arvalid : out std_logic;
    m_axi_arready : in  std_logic;
    m_axi_rdata   : in  std_logic_vector(63 downto 0);
    m_axi_rresp   : in  std_logic_vector(1 downto 0);
    m_axi_rlast   : in  std_logic;
    m_axi_rvalid  : in  std_logic;
    m_axi_rready  : out std_logic;
    m_axi_awaddr  : out std_logic_vector(31 downto 0);
    m_axi_awlen   : out std_logic_vector(7 downto 0);
    m_axi_awsize  : out std_logic_vector(2 downto 0);
    m_axi_awburst : out std_logic_vector(1 downto 0);
    m_axi_awcache : out std_logic_vector(3 downto 0);
    m_axi_awprot  : out std_logic_vector(2 downto 0);
    m_axi_awvalid : out std_logic;
    m_axi_awready : in  std_logic;
    m_axi_wdata   : out std_logic_vector(63 downto 0);
    m_axi_wstrb   : out std_logic_vector(7 downto 0);
    m_axi_wlast   : out std_logic;
    m_axi_wvalid  : out std_logic;
    m_axi_wready  : in  std_logic;
    m_axi_bresp   : in  std_logic_vector(1 downto 0);
    m_axi_bvalid  : in  std_logic;
    m_axi_bready  : out std_logic;
    -- 中斷
    irq           : out std_logic
  );
end entity;

architecture rtl of stereo_ip is
  function get_byte(w : std_logic_vector(63 downto 0); i : natural) return std_logic_vector is
  begin
    return w(8*i+7 downto 8*i);
  end function;

  function put_byte(w : std_logic_vector(63 downto 0); i : natural; b : std_logic_vector(7 downto 0))
    return std_logic_vector is
    variable r : std_logic_vector(63 downto 0) := w;
  begin
    r(8*i+7 downto 8*i) := b;
    return r;
  end function;

  signal rst : std_logic := '1';

  -- 暫存器介面
  signal start           : std_logic;
  signal src_l, src_r, dst : unsigned(31 downto 0);
  signal width, height   : unsigned(10 downto 0);
  signal aggr            : std_logic;
  signal dlim            : unsigned(6 downto 0);
  signal busy_r, busy    : std_logic := '0';
  signal done            : std_logic;
  signal sync_err        : std_logic;
  signal rd_err, axi_err : std_logic := '0';
  signal wr_err          : std_logic;

  -- 影像大小
  signal npix_c  : unsigned(21 downto 0) := (others => '0');   -- width * height（每 clk 更新）
  signal w_m1    : natural range 0 to 2047 := 0;               -- start 時鎖定 width - 1
  signal nwords  : unsigned(19 downto 0);
  signal nbytes  : unsigned(22 downto 0);

  -- 讀取端與輸入 PingPong
  signal pp_free, pp_wv  : std_logic_vector(1 downto 0);
  signal pp_wl           : std_logic;
  signal pp_wd           : std_logic_vector(63 downto 0);
  signal l_valid, r_valid : std_logic;
  signal l_data, r_data  : std_logic_vector(63 downto 0);
  signal rd_bursts       : unsigned(31 downto 0);
  signal rready_i        : std_logic;

  -- unpack → stereo_core
  signal u_on   : std_logic := '0';
  signal u_bi   : natural range 0 to 7 := 0;
  signal u_xrem : natural range 0 to 2047 := 0;               -- 本列還剩幾個像素（0 = 列尾）
  signal u_rem  : natural range 0 to 2**22 - 1 := 0;          -- 還剩幾個像素（0 = 最後一個）
  signal u_first : std_logic := '0';
  signal u_acc, u_pop : std_logic;
  signal s_tvalid, s_tready, s_tuser, s_tlast : std_logic;
  signal s_tdata : std_logic_vector(15 downto 0);

  -- stereo_core → pack
  signal m_tvalid, m_tready, m_tuser, m_tlast : std_logic;
  signal m_tdata : std_logic_vector(7 downto 0);
  signal p_on   : std_logic := '0';
  signal p_bi   : natural range 0 to 7 := 0;
  signal p_rem  : natural range 0 to 2**22 - 1 := 0;          -- 還剩幾個視差（0 = 最後一個）
  signal p_word : std_logic_vector(63 downto 0) := (others => '0');
  signal p_acc, p_wr, p_end : std_logic;
  signal o_free : std_logic;
  signal o_wd   : std_logic_vector(63 downto 0);
  signal o_wl   : std_logic;

  -- 輸出 PingPong → 寫入端
  signal o_valid, o_ready : std_logic;
  signal o_data  : std_logic_vector(63 downto 0);
  signal wr_done : std_logic;
  signal wr_bursts : unsigned(31 downto 0);

  -- PPA
  signal c_cycles, c_in_wait, c_out_blk : unsigned(31 downto 0) := (others => '0');
begin
  process (aclk)
  begin
    if rising_edge(aclk) then
      rst <= not aresetn;
    end if;
  end process;

  ---------------------------------------------------------------- 控制 / 狀態暫存器
  regs : entity work.stereo_regs
    generic map (D => D, MAX_W => MAX_W, AGG_W => AGG_W)
    port map (
      clk => aclk, rst => rst,
      s_axi_awaddr => s_axi_awaddr, s_axi_awvalid => s_axi_awvalid, s_axi_awready => s_axi_awready,
      s_axi_wdata => s_axi_wdata, s_axi_wstrb => s_axi_wstrb, s_axi_wvalid => s_axi_wvalid,
      s_axi_wready => s_axi_wready, s_axi_bresp => s_axi_bresp, s_axi_bvalid => s_axi_bvalid,
      s_axi_bready => s_axi_bready, s_axi_araddr => s_axi_araddr, s_axi_arvalid => s_axi_arvalid,
      s_axi_arready => s_axi_arready, s_axi_rdata => s_axi_rdata, s_axi_rresp => s_axi_rresp,
      s_axi_rvalid => s_axi_rvalid, s_axi_rready => s_axi_rready,
      start => start, src_l => src_l, src_r => src_r, dst => dst, width => width, height => height,
      aggr => aggr, dlim => dlim, busy => busy, done => done, sync_err => sync_err, axi_err => axi_err,
      ppa_cycles => c_cycles, ppa_rd_bursts => rd_bursts, ppa_wr_bursts => wr_bursts,
      ppa_in_wait => c_in_wait, ppa_out_blk => c_out_blk,
      irq => irq);

  busy   <= busy_r or start;     -- start 那一個 clk 也算忙碌
  done   <= wr_done;
  axi_err <= rd_err or wr_err;

  nwords <= resize(shift_right(npix_c + 7, 3), 20);
  nbytes <= resize(npix_c, 23);

  process (aclk)
  begin
    if rising_edge(aclk) then
      npix_c <= width * height;
      if rst = '1' then
        busy_r <= '0'; rd_err <= '0';
      else
        if start = '1' then
          busy_r <= '1';
          rd_err <= '0';
        elsif wr_done = '1' then
          busy_r <= '0';
        end if;
        if m_axi_rvalid = '1' and rready_i = '1' and m_axi_rresp /= "00" then
          rd_err <= '1';
        end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- DDR 讀取端 + PingPong L / R
  reader : entity work.ddr_reader
    generic map (BANK => BANK)
    port map (
      clk => aclk, rst => rst, start => start, base0 => src_l, base1 => src_r, nwords => nwords,
      rd_done => open, pp_free => pp_free, pp_valid => pp_wv, pp_last => pp_wl, pp_data => pp_wd,
      n_bursts => rd_bursts,
      m_araddr => m_axi_araddr, m_arlen => m_axi_arlen, m_arsize => m_axi_arsize, m_arburst => m_axi_arburst,
      m_arvalid => m_axi_arvalid, m_arready => m_axi_arready, m_rdata => m_axi_rdata, m_rresp => m_axi_rresp,
      m_rlast => m_axi_rlast, m_rvalid => m_axi_rvalid, m_rready => rready_i);
  m_axi_rready  <= rready_i;
  m_axi_arcache <= "0011";       -- normal、non-cacheable、bufferable
  m_axi_arprot  <= "000";

  ppl : entity work.pingpong_buf
    generic map (BANK => BANK, WIDTH => 64)
    port map (clk => aclk, clear => start, wr_free => pp_free(0), wr_valid => pp_wv(0), wr_data => pp_wd,
              wr_last => pp_wl, rd_valid => l_valid, rd_data => l_data, rd_ready => u_pop, banks_full => open);
  ppr : entity work.pingpong_buf
    generic map (BANK => BANK, WIDTH => 64)
    port map (clk => aclk, clear => start, wr_free => pp_free(1), wr_valid => pp_wv(1), wr_data => pp_wd,
              wr_last => pp_wl, rd_valid => r_valid, rd_data => r_data, rd_ready => u_pop, banks_full => open);

  ---------------------------------------------------------------- unpack：1 word → 8 對像素
  s_tvalid <= u_on and l_valid and r_valid;
  s_tdata  <= get_byte(r_data, u_bi) & get_byte(l_data, u_bi);
  s_tuser  <= u_first;
  s_tlast  <= '1' when u_xrem = 0 else '0';
  u_acc    <= s_tvalid and s_tready;
  u_pop    <= '1' when u_acc = '1' and (u_bi = 7 or u_rem = 0) else '0';   -- 用完一個 word 才取下一個

  -- 像素數、列內位置都用倒數計數器：判斷「最後一個」只需和 0 比較（150 MHz 時序）
  process (aclk)
  begin
    if rising_edge(aclk) then
      if rst = '1' then
        u_on <= '0';
      elsif start = '1' then
        u_on <= '1'; u_bi <= 0; u_first <= '1';
        u_rem  <= to_integer(npix_c) - 1;          -- start 時 width、height 已檢查 >= 5，npix_c > 0
        u_xrem <= to_integer(width) - 1;
        w_m1   <= to_integer(width) - 1;
      elsif u_acc = '1' then
        u_first <= '0';
        if u_rem = 0 then u_on <= '0'; else u_rem <= u_rem - 1; end if;
        if u_bi = 7 then u_bi <= 0; else u_bi <= u_bi + 1; end if;
        if u_xrem = 0 then u_xrem <= w_m1; else u_xrem <= u_xrem - 1; end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------- 運算核心
  core : entity work.stereo_core
    generic map (D => D, MAX_W => MAX_W, AGG_W => AGG_W)
    port map (
      clk => aclk, rst => rst, start => start, width => width, height => height, aggr => aggr, dlim => dlim,
      busy => open, done => open, sync_err => sync_err,
      s_axis_tvalid => s_tvalid, s_axis_tready => s_tready, s_axis_tdata => s_tdata,
      s_axis_tuser => s_tuser, s_axis_tlast => s_tlast,
      m_axis_tvalid => m_tvalid, m_axis_tready => m_tready, m_axis_tdata => m_tdata,
      m_axis_tuser => m_tuser, m_axis_tlast => m_tlast);

  ---------------------------------------------------------------- pack：8 個視差 → 1 word
  -- 湊滿一個 word（或最後一個視差）時寫進輸出 PingPong，需要 wr_free；其餘視差先存在 p_word
  p_end    <= '1' when p_bi = 7 or p_rem = 0 else '0';
  m_tready <= '1' when p_on = '1' and (p_end = '0' or o_free = '1') else '0';
  p_acc    <= m_tvalid and m_tready;
  p_wr     <= p_acc and p_end;
  o_wd     <= put_byte(p_word, p_bi, m_tdata);
  o_wl     <= '1' when p_wr = '1' and p_rem = 0 else '0';

  process (aclk)
  begin
    if rising_edge(aclk) then
      if rst = '1' then
        p_on <= '0';
      elsif start = '1' then
        p_on <= '1'; p_bi <= 0; p_word <= (others => '0');
        p_rem <= to_integer(npix_c) - 1;
      elsif p_acc = '1' then
        if p_rem = 0 then p_on <= '0'; else p_rem <= p_rem - 1; end if;
        if p_end = '1' then
          p_word <= (others => '0');              -- 最後一個 word 未用到的 byte 為 0
          p_bi   <= 0;
        else
          p_word <= put_byte(p_word, p_bi, m_tdata);
          p_bi   <= p_bi + 1;
        end if;
      end if;
    end if;
  end process;

  ppo : entity work.pingpong_buf
    generic map (BANK => BANK, WIDTH => 64)
    port map (clk => aclk, clear => start, wr_free => o_free, wr_valid => p_wr,
              wr_data => o_wd, wr_last => o_wl,
              rd_valid => o_valid, rd_data => o_data, rd_ready => o_ready, banks_full => open);

  ---------------------------------------------------------------- DDR 寫入端
  writer : entity work.ddr_writer
    generic map (BANK => BANK)
    port map (
      clk => aclk, rst => rst, start => start, base => dst, nbytes => nbytes,
      wr_done => wr_done, wr_err => wr_err,
      src_valid => o_valid, src_data => o_data, src_ready => o_ready, n_bursts => wr_bursts,
      m_awaddr => m_axi_awaddr, m_awlen => m_axi_awlen, m_awsize => m_axi_awsize, m_awburst => m_axi_awburst,
      m_awvalid => m_axi_awvalid, m_awready => m_axi_awready, m_wdata => m_axi_wdata, m_wstrb => m_axi_wstrb,
      m_wlast => m_axi_wlast, m_wvalid => m_axi_wvalid, m_wready => m_axi_wready, m_bresp => m_axi_bresp,
      m_bvalid => m_axi_bvalid, m_bready => m_axi_bready);
  m_axi_awcache <= "0011";
  m_axi_awprot  <= "000";

  ---------------------------------------------------------------- PPA 計數器
  process (aclk)
  begin
    if rising_edge(aclk) then
      if rst = '1' or start = '1' then
        c_cycles <= (others => '0'); c_in_wait <= (others => '0'); c_out_blk <= (others => '0');
      else
        if busy_r = '1' then c_cycles <= c_cycles + 1; end if;
        if u_on = '1' and u_acc = '0' then c_in_wait <= c_in_wait + 1; end if;
        if m_tvalid = '1' and m_tready = '0' then c_out_blk <= c_out_blk + 1; end if;
      end if;
    end if;
  end process;
end architecture;
