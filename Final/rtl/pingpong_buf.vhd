-- PingPong 緩衝器（雙 bank），依實驗室記憶體架構的 Layer 2 PingPong 規格自行實作
--
--   寫入端（DDR 讀取 burst 寫進來）：
--     wr_free = 目前要寫的 bank 是空的，讀取排程器看到 1 才替這顆 PingPong 發一個 burst
--     每個 wr_valid 寫一個 word；寫滿 BANK 個 word，或遇到 wr_last（一張影像的最後一個 word），這個 bank 就封存
--   讀出端（送往 IP）：first-word fall-through（FWFT）
--     rd_valid = 1 時 rd_data 已經是目前的 word；rd_ready = 1 表示這一拍取走
--     BRAM 讀出有 1 clk 延遲，所以讀取位址用「下一個位址」（取走時 = rptr + 1，否則 = rptr），
--     讓輸出暫存器永遠存著目前 rptr 的資料（避免第一個 word 重複、最後一個 word 遺失）
--   bank 封存後隔 1 clk 才對讀出端可見，確保最後寫入的 word 已進 BRAM
--   兩個 bank 的狀態（full、word 數）只在同一個 process 更新，避免多重 driver
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pingpong_buf is
  generic (
    BANK  : positive := 64;    -- 每個 bank 的 word 數
    WIDTH : positive := 64     -- word 寬度
  );
  port (
    clk      : in  std_logic;
    clear    : in  std_logic;  -- 同步清除（每張影像開始時）
    -- 寫入端
    wr_free  : out std_logic;
    wr_valid : in  std_logic;
    wr_data  : in  std_logic_vector(WIDTH-1 downto 0);
    wr_last  : in  std_logic;
    -- 讀出端（FWFT）
    rd_valid : out std_logic;
    rd_data  : out std_logic_vector(WIDTH-1 downto 0);
    rd_ready : in  std_logic;
    -- 監控
    banks_full : out std_logic_vector(1 downto 0)
  );
end entity;

architecture rtl of pingpong_buf is
  type ram_t is array (0 to 2*BANK-1) of std_logic_vector(WIDTH-1 downto 0);
  signal ram : ram_t;

  type cnt_arr is array (0 to 1) of natural range 0 to BANK;
  signal full    : std_logic_vector(1 downto 0) := "00";
  signal cnt     : cnt_arr := (others => 0);
  signal wb, rb  : natural range 0 to 1 := 0;
  signal wptr    : natural range 0 to BANK-1 := 0;
  signal rptr    : natural range 0 to BANK-1 := 0;
  signal seal    : std_logic := '0';          -- 上一拍封存了 bank seal_b
  signal seal_b  : natural range 0 to 1 := 0;
  signal seal_n  : natural range 0 to BANK := 0;
  signal pop     : std_logic;
  signal raddr   : natural range 0 to 2*BANK-1;
  signal waddr   : natural range 0 to 2*BANK-1;
  signal rvalid  : std_logic;
begin
  rvalid  <= full(rb);
  rd_valid <= rvalid;
  pop     <= rvalid and rd_ready;
  wr_free <= '1' when full(wb) = '0' and not (seal = '1' and seal_b = wb) else '0';
  banks_full <= full;

  -- look-ahead 讀取位址
  process (pop, rptr, rb, cnt)
  begin
    if pop = '1' then
      if rptr = cnt(rb) - 1 then
        raddr <= (1 - rb) * BANK;               -- 換到另一個 bank 的第 0 個 word
      else
        raddr <= rb * BANK + rptr + 1;
      end if;
    else
      raddr <= rb * BANK + rptr;
    end if;
  end process;

  waddr <= wb * BANK + wptr;

  -- BRAM：一個寫入埠、一個讀出埠（讀出暫存）
  process (clk)
  begin
    if rising_edge(clk) then
      if wr_valid = '1' then
        ram(waddr) <= wr_data;
      end if;
      rd_data <= ram(raddr);
    end if;
  end process;

  -- 狀態
  process (clk)
  begin
    if rising_edge(clk) then
      if clear = '1' then
        full <= "00"; cnt <= (others => 0);
        wb <= 0; rb <= 0; wptr <= 0; rptr <= 0; seal <= '0';
      else
        -- 寫入端：寫滿或最後一個 word → 封存
        seal <= '0';
        if wr_valid = '1' then
          if wptr = BANK-1 or wr_last = '1' then
            seal   <= '1';
            seal_b <= wb;
            seal_n <= wptr + 1;
            wptr   <= 0;
            wb     <= 1 - wb;
          else
            wptr <= wptr + 1;
          end if;
        end if;
        -- 封存在下一拍生效
        if seal = '1' then
          full(seal_b) <= '1';
          cnt(seal_b)  <= seal_n;
        end if;
        -- 讀出端
        if pop = '1' then
          if rptr = cnt(rb) - 1 then
            full(rb) <= '0';
            rptr <= 0;
            rb   <= 1 - rb;
          else
            rptr <= rptr + 1;
          end if;
        end if;
      end if;
    end if;
  end process;
end architecture;
