-- DDR 讀取端：AXI4 讀取 Master + 左右兩通道讀取排程器
--
--   start 時鎖定兩個通道的起始位址（byte，須 256 B 對齊）與各自的 word 數（每 word 64 bit = 8 個灰階像素；
--     校正階段通道 1 讀的是查表，長度和通道 0 不同）
--   讀取排程：通道 0（左）、通道 1（右）輪流（round-robin）。一個通道可以發 burst 的條件：
--     還有 word 沒讀、它的 PingPong 有空 bank（pp_free = 1）、目前沒有其他 burst 在進行
--   每個 burst 長度 = BANK 個 word（最後一個可較短）；起始位址 256 B 對齊且 BANK*8 整除 4096，因此不跨 4 KB 邊界
--   R channel 的資料寫進該通道的 PingPong；最後一個 word 帶 pp_last
--   rready 固定為 1：只有在 PingPong 有一整個空 bank 時才發請求，資料一定放得下
--   兩通道都讀完、最後一個 burst 結束時 rd_done 拉高 1 clk
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ddr_reader is
  generic (
    BANK : positive := 32           -- burst 長度（word），= PingPong 一個 bank
  );
  port (
    clk      : in  std_logic;
    rst      : in  std_logic;
    start    : in  std_logic;
    base0    : in  unsigned(31 downto 0);
    base1    : in  unsigned(31 downto 0);
    nwords   : in  unsigned(19 downto 0);   -- 通道 0 的 word 數
    nwords1  : in  unsigned(19 downto 0);   -- 通道 1 的 word 數
    rd_done  : out std_logic;
    -- 通道 0 / 1 的 PingPong 寫入端
    pp_free  : in  std_logic_vector(1 downto 0);
    pp_valid : out std_logic_vector(1 downto 0);
    pp_last  : out std_logic;
    pp_data  : out std_logic_vector(63 downto 0);
    -- 監控
    n_bursts : out unsigned(31 downto 0);
    -- AXI4 讀取 Master
    m_araddr  : out std_logic_vector(31 downto 0);
    m_arlen   : out std_logic_vector(7 downto 0);
    m_arsize  : out std_logic_vector(2 downto 0);
    m_arburst : out std_logic_vector(1 downto 0);
    m_arvalid : out std_logic;
    m_arready : in  std_logic;
    m_rdata   : in  std_logic_vector(63 downto 0);
    m_rresp   : in  std_logic_vector(1 downto 0);
    m_rlast   : in  std_logic;
    m_rvalid  : in  std_logic;
    m_rready  : out std_logic
  );
end entity;

architecture rtl of ddr_reader is
  type state_t is (S_IDLE, S_ARB, S_ADDR, S_DATA);
  signal state : state_t := S_IDLE;

  type addr_arr is array (0 to 1) of unsigned(31 downto 0);
  type cnt_arr  is array (0 to 1) of natural range 0 to 2**20;
  signal addr    : addr_arr := (others => (others => '0'));
  signal remain  : cnt_arr  := (others => 0);
  signal ch      : natural range 0 to 1 := 0;     -- 目前 burst 的通道
  signal last_ch : natural range 0 to 1 := 1;     -- 上一次服務的通道（round-robin）
  signal blen    : natural range 1 to BANK := 1;  -- 目前 burst 的 word 數
  signal beat    : natural range 0 to BANK := 0;
  signal final_b : std_logic := '0';              -- 目前 burst 是該通道的最後一個
  signal bursts  : unsigned(31 downto 0) := (others => '0');
  signal done_i  : std_logic := '0';
  signal rfire   : std_logic;
begin
  assert (BANK * 8) <= 4096 and (4096 mod (BANK * 8)) = 0
    report "ddr_reader: BANK*8 must divide 4096" severity failure;

  m_arsize  <= "011";                      -- 8 byte / beat
  m_arburst <= "01";                       -- INCR
  m_rready  <= '1';
  m_arvalid <= '1' when state = S_ADDR else '0';
  m_araddr  <= std_logic_vector(addr(ch));
  m_arlen   <= std_logic_vector(to_unsigned(blen - 1, 8));

  rfire    <= m_rvalid when state = S_DATA else '0';
  pp_data  <= m_rdata;
  pp_valid(0) <= rfire when ch = 0 else '0';
  pp_valid(1) <= rfire when ch = 1 else '0';
  pp_last  <= rfire and final_b and m_rlast;
  rd_done  <= done_i;
  n_bursts <= bursts;

  process (clk)
    variable want0, want1 : boolean;
    variable pick : integer range -1 to 1;
    variable n    : natural;
  begin
    if rising_edge(clk) then
      done_i <= '0';
      if rst = '1' then
        state <= S_IDLE;
      elsif start = '1' then
        addr(0)   <= base0;
        addr(1)   <= base1;
        remain(0) <= to_integer(nwords);
        remain(1) <= to_integer(nwords1);
        last_ch   <= 1;
        bursts    <= (others => '0');
        state     <= S_ARB;
      else
        case state is
          when S_IDLE => null;

          when S_ARB =>
            want0 := remain(0) > 0 and pp_free(0) = '1';
            want1 := remain(1) > 0 and pp_free(1) = '1';
            pick := -1;
            if want0 and want1 then
              pick := 1 - last_ch;                -- 輪到上次沒服務的那邊
            elsif want0 then
              pick := 0;
            elsif want1 then
              pick := 1;
            end if;
            if pick >= 0 then
              n := remain(pick);
              if n > BANK then n := BANK; end if;
              ch      <= pick;
              last_ch <= pick;
              blen    <= n;
              beat    <= 0;
              if remain(pick) = n then final_b <= '1'; else final_b <= '0'; end if;
              state   <= S_ADDR;
            elsif remain(0) = 0 and remain(1) = 0 then
              done_i <= '1';
              state  <= S_IDLE;
            end if;

          when S_ADDR =>
            if m_arready = '1' then
              bursts <= bursts + 1;
              state  <= S_DATA;
            end if;

          when S_DATA =>
            if m_rvalid = '1' then
              if m_rlast = '1' then
                addr(ch)   <= addr(ch) + to_unsigned(blen * 8, 32);
                remain(ch) <= remain(ch) - blen;
                state      <= S_ARB;
              end if;
            end if;
        end case;
      end if;
    end if;
  end process;
end architecture;
