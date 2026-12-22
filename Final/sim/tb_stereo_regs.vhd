-- stereo_regs 單元測試（AXI4-Lite Slave、中斷）
--   CPU 端：AXI4-Lite 主控 procedure（AW / W 同時、W 先到、AW 先到；B、R 延遲收下）
--   IP 端模型：收到 start 後 busy = 1 維持 BUSY_CLK clk，接著 done 1 clk
--   測試：重置值、PARAM、位址暫存器（低 8 bit 為 0、WSTRB 部分寫入）、寬高、未定義位址、唯讀暫存器不可寫、
--         START → busy → done → INT_STATUS / irq / STATUS.DONE、W1C 清除、忙碌中 START 忽略、
--         寬高不合法 → CFG_ERR 中斷且不啟動、sync_err / axi_err 由 0 變 1 → ERR 中斷、INT_ENABLE 遮罩、
--         PPA 計數器讀回、B / R 延遲時 valid 與資料保持不變
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.all;

entity tb_stereo_regs is
end entity;

architecture sim of tb_stereo_regs is
  constant T        : time := 10 ns;
  constant BUSY_CLK : positive := 20;

  signal clk : std_logic := '0';
  signal rst : std_logic := '1';

  signal awaddr, araddr : std_logic_vector(6 downto 0) := (others => '0');
  signal awvalid, wvalid, bready, arvalid, rready : std_logic := '0';
  signal awready, wready, bvalid, arready, rvalid : std_logic;
  signal wdata  : std_logic_vector(31 downto 0) := (others => '0');
  signal wstrb  : std_logic_vector(3 downto 0) := (others => '1');
  signal bresp, rresp : std_logic_vector(1 downto 0);
  signal rdata  : std_logic_vector(31 downto 0);

  signal start, irq : std_logic;
  signal src_l, src_r, dst : unsigned(31 downto 0);
  signal width, height : unsigned(10 downto 0);
  signal busy, done : std_logic := '0';
  signal sync_err, axi_err : std_logic := '0';
  signal p_cyc, p_rdb, p_wrb, p_inw, p_blk : unsigned(31 downto 0) := (others => '0');

  signal n_start   : natural := 0;
  signal start_bad : boolean := false;     -- start 連續 2 clk 或忙碌中出現
  signal aggr_s : std_logic;
  signal dlim_s : unsigned(6 downto 0);
  signal uniq_s : unsigned(5 downto 0);
  signal tex_s  : unsigned(11 downto 0);
  signal lr_s   : std_logic;
  signal rect_s, mir_s : std_logic;
  signal raw_l_s, raw_r_s, map_l_s, map_r_s : unsigned(31 downto 0);
begin
  clk <= not clk after T / 2;

  dut : entity work.stereo_regs
    generic map (D => 128, MAX_W => 1280)
    port map (clk, rst,
              awaddr, awvalid, awready, wdata, wstrb, wvalid, wready, bresp, bvalid, bready,
              araddr, arvalid, arready, rdata, rresp, rvalid, rready,
              start, src_l, src_r, dst, width, height, aggr_s, dlim_s, uniq_s, tex_s, lr_s,
              rect_s, mir_s, raw_l_s, raw_r_s, map_l_s, map_r_s,
              busy, done, sync_err, axi_err, p_cyc, p_rdb, p_wrb, p_inw, p_blk, p_cyc, irq);

  -- IP 端模型：只負責 busy / done
  ipm : process
  begin
    wait until rising_edge(clk);
    if start = '1' then
      busy <= '1';
      for i in 1 to BUSY_CLK loop wait until rising_edge(clk); end loop;
      busy <= '0'; done <= '1';
      wait until rising_edge(clk);
      done <= '0';
    end if;
  end process;

  -- start 監看：每個 clk 都檢查（IP 模型忙碌時不看 start，不能靠它計數）
  smon : process
    variable prev : std_logic := '0';
  begin
    wait until rising_edge(clk);
    if start = '1' then
      n_start <= n_start + 1;
      if busy = '1' or prev = '1' then start_bad <= true; end if;
    end if;
    prev := start;
  end process;

  stim : process
    variable errs : natural := 0;
    variable v    : std_logic_vector(31 downto 0);
    variable n0   : natural;

    procedure tick(n : natural := 1) is
    begin
      for i in 1 to n loop wait until rising_edge(clk); end loop;
    end procedure;

    -- 等待交握時用：超過 50 clk 視為錯誤並結束模擬，避免卡住
    procedure guard(k : inout natural; what : string) is
    begin
      k := k + 1;
      if k > 50 then
        report what & " timeout" severity error;
        report "tb_stereo_regs FAIL: handshake timeout" severity error;
        finish;
      end if;
    end procedure;

    procedure check(name : string; got, exp : std_logic_vector) is
    begin
      if got /= exp then
        errs := errs + 1;
        report name & " got " & integer'image(to_integer(unsigned(got))) & " exp "
               & integer'image(to_integer(unsigned(exp))) severity error;
      end if;
    end procedure;

    procedure check_b(name : string; cond : boolean) is
    begin
      if not cond then errs := errs + 1; report name & " failed" severity error; end if;
    end procedure;

    -- mode 0：AW、W 同時；1：W 先、AW 晚 3 clk；2：AW 先、W 晚 3 clk。bdly：B 晚幾 clk 收
    procedure wr(a : natural; d : std_logic_vector(31 downto 0); s : std_logic_vector(3 downto 0) := "1111";
                 mode : natural := 0; bdly : natural := 0) is
      variable aw_ok, w_ok : boolean := false;
      variable k : natural := 0;
    begin
      awaddr <= std_logic_vector(to_unsigned(a, 7));
      wdata  <= d;
      wstrb  <= s;
      if mode /= 2 then wvalid <= '1'; end if;
      if mode /= 1 then awvalid <= '1'; end if;
      while not (aw_ok and w_ok) loop
        tick;
        k := k + 1;
        if awvalid = '1' and awready = '1' then aw_ok := true; awvalid <= '0'; end if;
        if wvalid = '1' and wready = '1' then w_ok := true; wvalid <= '0'; end if;
        if k = 3 and mode = 1 and not aw_ok then awvalid <= '1'; end if;
        if k = 3 and mode = 2 and not w_ok then wvalid <= '1'; end if;
        if k > 50 then report "write handshake timeout" severity error; errs := errs + 1; exit; end if;
      end loop;
      k := 0;
      for i in 1 to bdly loop                -- B 延遲收下：bvalid 一旦拉高就要保持
        tick;
        if i > 2 and bvalid /= '1' then report "bvalid dropped before bready" severity error; errs := errs + 1; end if;
      end loop;
      bready <= '1';
      loop
        tick;
        exit when bvalid = '1';
        guard(k, "B");
      end loop;
      check("bresp", bresp, "00");
      bready <= '0';
    end procedure;

    procedure rd(a : natural; d : out std_logic_vector(31 downto 0); rdly : natural := 0) is
      variable first : std_logic_vector(31 downto 0);
      variable seen  : boolean := false;
      variable k     : natural := 0;
    begin
      araddr  <= std_logic_vector(to_unsigned(a, 7));
      arvalid <= '1';
      loop
        tick;
        exit when arready = '1';
        guard(k, "AR");
      end loop;
      k := 0;
      arvalid <= '0';
      for i in 1 to rdly loop                -- R 延遲收下：rvalid、rdata 保持不變
        tick;
        if rvalid = '1' then
          if not seen then first := rdata; seen := true;
          elsif rdata /= first then report "rdata changed while rvalid held" severity error; errs := errs + 1; end if;
        elsif seen then
          report "rvalid dropped before rready" severity error; errs := errs + 1;
        end if;
      end loop;
      rready <= '1';
      loop
        tick;
        exit when rvalid = '1';
        guard(k, "R");
      end loop;
      d := rdata;
      rready <= '0';
    end procedure;
  begin
    tick(5);
    rst <= '0';
    tick(2);

    -- 重置值、PARAM
    rd(16#24#, v); check("PARAM", v, x"05000080");     -- MAX_W 1280 << 16 | D 128
    rd(16#04#, v); check("STATUS reset", v, x"00000000");
    rd(16#08#, v); check("INT_STATUS reset", v, x"00000000");

    -- 位址暫存器：低 8 bit 讀回 0，輸出也是 0
    wr(16#10#, x"12345678");             rd(16#10#, v); check("SRC_L", v, x"12345600");
    wr(16#14#, x"0ABCDEFF", mode => 1);  rd(16#14#, v); check("SRC_R", v, x"0ABCDE00");
    wr(16#18#, x"1F000100", mode => 2);  rd(16#18#, v); check("DST", v, x"1F000100");
    wr(16#18#, x"AABBCCDD", "1100");     rd(16#18#, v); check("DST WSTRB", v, x"AABB0100");
    check("src_l port", std_logic_vector(src_l), x"12345600");
    check("dst port",   std_logic_vector(dst),   x"AABB0100");

    -- 寬高（只有 bit 10:0）
    wr(16#1C#, x"FFFFF9C2", bdly => 3);  rd(16#1C#, v, rdly => 3); check("WIDTH", v, x"000001C2");  -- 450
    wr(16#20#, x"00000177");             rd(16#20#, v); check("HEIGHT", v, x"00000177");           -- 375
    check("width port", std_logic_vector(width), std_logic_vector(to_unsigned(450, 11)));

    -- AGG：bit 30:24 DLIM、bit 16 AGGR 可寫；視窗邊長 9、AGG_W = 512 唯讀；AGGR = 1 時寬度超過 AGG_W 不啟動
    rd(16#3C#, v);                       check("AGG reset value", v, x"00900200");
    wr(16#3C#, x"FFFFFFFF");             rd(16#3C#, v); check("AGG write all", v, x"7F910200");
    check("aggr port", aggr_s & std_logic_vector(dlim_s), "11111111");
    wr(16#1C#, x"00000201");  wr(16#00#, x"00000001");                       -- WIDTH = 513
    rd(16#04#, v);                       check("AGG width limit (CFG_ERR)", v, x"00000010");
    wr(16#08#, x"00000002");                                                 -- 清除 ERR 中斷
    wr(16#1C#, x"000001C2");
    wr(16#3C#, x"2F000000", s => "1000"); rd(16#3C#, v); check("AGG WSTRB DLIM only", v, x"2F910200");
    wr(16#3C#, x"00000000");             rd(16#3C#, v); check("AGG off", v, x"00900200");

    -- FILT：bit 5:0 UNIQ、bit 27:16 TEX 可寫，其他位元讀回 0
    rd(16#58#, v);                       check("FILT reset value", v, x"00000000");
    wr(16#58#, x"FFFFFFFF");             rd(16#58#, v); check("FILT write all", v, x"8FFF003F");
    check("filt ports", lr_s & std_logic_vector(uniq_s) & std_logic_vector(tex_s), "1111111" & x"FFF");
    wr(16#1C#, x"0000007F");  wr(16#00#, x"00000001");                       -- WIDTH = 127 < LR_MIN_W (192)
    rd(16#04#, v);                       check("LR width limit (CFG_ERR)", v, x"00000010");
    wr(16#08#, x"00000002");                                                 -- 清除 ERR 中斷
    wr(16#1C#, x"000001C2");
    wr(16#58#, x"01230008", s => "0001"); rd(16#58#, v); check("FILT WSTRB UNIQ only", v, x"8FFF0008");
    wr(16#58#, x"01230008", s => "1100"); rd(16#58#, v); check("FILT WSTRB TEX only", v, x"01230008");
    wr(16#58#, x"00000000");             rd(16#58#, v); check("FILT off", v, x"00000000");

    -- 唯讀暫存器
    wr(16#24#, x"FFFFFFFF");             rd(16#24#, v); check("PARAM after write", v, x"05000080");
    rd(16#00#, v);                       check("CTRL reads 0", v, x"00000000");

    -- 正常啟動：INT_ENABLE = DONE | ERR
    wr(16#0C#, x"00000003");
    n0 := n_start;
    wr(16#00#, x"00000001");
    tick(2);
    check_b("one start pulse", n_start = n0 + 1);
    rd(16#04#, v); check("STATUS busy", v, x"00000001");
    wr(16#00#, x"00000001");              -- 忙碌中再寫 START：忽略
    tick(BUSY_CLK + 5);
    check_b("start ignored while busy", n_start = n0 + 1);
    rd(16#04#, v); check("STATUS done", v, x"00000002");
    rd(16#08#, v); check("INT_STATUS done", v, x"00000001");
    check_b("irq after done", irq = '1');
    wr(16#08#, x"00000002");              -- 清 ERR（沒有設）不影響 DONE
    rd(16#08#, v); check("INT_STATUS W1C other bit", v, x"00000001");
    wr(16#08#, x"00000001");
    rd(16#08#, v); check("INT_STATUS cleared", v, x"00000000");
    tick;
    check_b("irq cleared", irq = '0');

    -- 寬高不合法：不啟動，CFG_ERR、ERR 中斷
    wr(16#1C#, x"00000004");
    n0 := n_start;
    wr(16#00#, x"00000001");
    tick(3);
    check_b("no start with width 4", n_start = n0);
    rd(16#04#, v); check("STATUS cfg_err", v, x"00000012");   -- CFG_ERR + 上一張的 DONE
    rd(16#08#, v); check("INT_STATUS err", v, x"00000002");
    check_b("irq on cfg err", irq = '1');
    wr(16#08#, x"00000002");
    wr(16#1C#, x"00000501");              -- 1281 > MAX_W
    wr(16#00#, x"00000001");
    tick(3);
    check_b("no start with width 1281", n_start = n0);
    wr(16#08#, x"00000002");
    wr(16#1C#, x"00000500");              -- 1280：合法
    wr(16#20#, x"00000004");              -- 高 4：不合法
    wr(16#00#, x"00000001");
    tick(3);
    check_b("no start with height 4", n_start = n0);
    wr(16#08#, x"00000002");
    wr(16#20#, x"00000005");
    wr(16#00#, x"00000001");              -- 1280 x 5：合法，CFG_ERR 清除
    tick(2);
    check_b("start with 1280x5", n_start = n0 + 1);
    rd(16#04#, v); check("STATUS cfg_err cleared", v, x"00000001");
    tick(BUSY_CLK + 3);
    wr(16#08#, x"00000003");

    -- sync_err / axi_err 由 0 變 1 → ERR；INT_ENABLE 只開 DONE 時 irq 不拉高
    wr(16#0C#, x"00000001");
    sync_err <= '1'; tick(3);
    rd(16#08#, v); check("INT_STATUS sync_err", v, x"00000002");
    check_b("irq masked", irq = '0');
    rd(16#04#, v); check("STATUS sync_err", v, x"00000006");
    wr(16#08#, x"00000002");
    tick(3);
    rd(16#08#, v); check("sync_err held: no new event", v, x"00000000");
    wr(16#0C#, x"00000002");
    axi_err <= '1'; tick(3);              -- sync_err 已是 1，axi_err 再拉高不是新的上升（OR 後仍為 1）
    rd(16#08#, v); check("no event while OR stays 1", v, x"00000000");
    sync_err <= '0'; axi_err <= '0'; tick(2);
    axi_err <= '1'; tick(3);
    rd(16#08#, v); check("INT_STATUS axi_err", v, x"00000002");
    check_b("irq err enabled", irq = '1');
    rd(16#04#, v); check("STATUS axi_err", v, x"0000000A");
    axi_err <= '0';
    wr(16#08#, x"00000002");
    tick;
    check_b("irq cleared 2", irq = '0');

    -- INT_ENABLE 只開 ERR：DONE 記在 INT_STATUS，但 irq 不拉高
    n0 := n_start;
    wr(16#00#, x"00000001");
    tick(BUSY_CLK + 5);
    check_b("start for masked done", n_start = n0 + 1);
    rd(16#08#, v); check("INT_STATUS done (masked)", v, x"00000001");
    check_b("irq masked for done", irq = '0');
    wr(16#08#, x"00000001");

    -- PPA 計數器
    p_cyc <= x"0002A1C4"; p_rdb <= x"00000A50"; p_wrb <= x"00000294"; p_inw <= x"00000007"; p_blk <= x"DEADBEEF";
    tick;
    rd(16#28#, v); check("CYCLES", v, x"0002A1C4");
    rd(16#2C#, v); check("RD_BURSTS", v, x"00000A50");
    rd(16#30#, v); check("WR_BURSTS", v, x"00000294");
    rd(16#34#, v); check("IN_WAIT", v, x"00000007");
    rd(16#38#, v, rdly => 4); check("OUT_BLOCKED", v, x"DEADBEEF");

    check_b("start pulse width / busy", not start_bad);
    if errs = 0 then
      report "tb_stereo_regs PASS";
    else
      report "tb_stereo_regs FAIL: " & integer'image(errs) & " errors" severity error;
    end if;
    finish;
  end process;
end architecture;
