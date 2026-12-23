-- Winner-take-all：D 個 cost（Hamming distance，聚合時為 9x9 加總）取最小值的索引（視差），同分取較小的索引
--   costs：cost k 位於 costs(CW*k+CW-1 downto CW*k)
--   二元比較樹，每層一級暫存器；D 必須是 2 的次方，延遲 log2(D) clk
--   每個比較節點左邊為較小索引，left <= right 時選 left，因此同分保留最小索引
--   min2（唯一性檢查用）：視差 |k - disp| >= 2 的 cost 中的最小值（排除最佳值與左右相鄰兩個）；沒有這種 k 時為全 1
--     每個節點（子樹 = 一段連續索引）另外保存：
--       c2 = 子樹內 |k - i1| >= 2 的最小 cost、xlo = 去掉最左索引後的最小 cost、xhi = 去掉最右索引後的最小 cost
--     合併左子樹 A、右子樹 B（A 的索引都比 B 小）：相鄰 adj = (A.i1 + 1 = B.i1)
--       A 勝：c2 = min(A.c2, adj ? B.xlo : B.c1)；B 勝：c2 = min(B.c2, adj ? A.xhi : A.c1)
--       xlo = min(A.xlo, B.c1)、xhi = min(A.c1, B.xhi)
--     B 的元素中只有最左一個可能和 A.i1 相鄰（反之亦然），因此結果與直接排除 disp - 1 .. disp + 1 後取最小值相同
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity wta is
  generic (
    D  : positive := 16;   -- 視差數
    CW : positive := 5     -- cost 位元寬
  );
  port (
    clk       : in  std_logic;
    in_valid  : in  std_logic;
    costs     : in  std_logic_vector(D*CW-1 downto 0);
    out_valid : out std_logic;
    disp      : out unsigned(integer(ceil(log2(real(D)))) - 1 downto 0);
    min_cost  : out unsigned(CW-1 downto 0);
    min2      : out unsigned(CW-1 downto 0)
  );
end entity;

architecture rtl of wta is
  constant LOGD : natural := integer(ceil(log2(real(D))));

  type cost_arr  is array (0 to D-1) of unsigned(CW-1 downto 0);
  type idx_arr   is array (0 to D-1) of unsigned(LOGD-1 downto 0);
  type cost_tree is array (1 to LOGD) of cost_arr;
  type idx_tree  is array (1 to LOGD) of idx_arr;

  -- 第 0 層（輸入）與第 1 .. LOGD 層（暫存器）分成不同 signal：
  -- process 內以迴圈變數索引時，driver 會涵蓋整個陣列，若第 0 層也放在同一個陣列，會與外部的指定形成多重 driver
  signal c_in  : cost_arr;
  signal c_t   : cost_tree;
  signal i_t   : idx_tree;
  signal s_t, lo_t, hi_t : cost_tree;          -- c2、xlo、xhi
  signal v_t   : std_logic_vector(1 to LOGD) := (others => '0');
begin
  assert 2**LOGD = D report "wta: D must be a power of 2" severity failure;   -- xvhdl 字串只接受 ASCII

  gen_in : for k in 0 to D-1 generate
    c_in(k) <= unsigned(costs(CW*k+CW-1 downto CW*k));
  end generate;

  process (clk)
    variable a_c, b_c : unsigned(CW-1 downto 0);
    variable a_i, b_i : unsigned(LOGD-1 downto 0);
    variable a_s, b_s, a_lo, b_lo, a_hi, b_hi : unsigned(CW-1 downto 0);
    variable ca, cb   : unsigned(CW-1 downto 0);   -- A 勝、B 勝時的 c2 候選
    variable adj      : boolean;
    constant ONES     : unsigned(CW-1 downto 0) := (others => '1');
  begin
    if rising_edge(clk) then
      for s in 1 to LOGD loop
        for n in 0 to D / 2**s - 1 loop
          if s = 1 then                 -- 第 1 層直接比較輸入，索引 = 原始位置
            a_c := c_in(2*n);     a_i := to_unsigned(2*n, LOGD);
            b_c := c_in(2*n+1);   b_i := to_unsigned(2*n+1, LOGD);
            a_s := ONES; b_s := ONES; a_lo := ONES; b_lo := ONES; a_hi := ONES; b_hi := ONES;
          else
            a_c := c_t(s-1)(2*n);   a_i := i_t(s-1)(2*n);
            b_c := c_t(s-1)(2*n+1); b_i := i_t(s-1)(2*n+1);
            a_s := s_t(s-1)(2*n);   a_lo := lo_t(s-1)(2*n);   a_hi := hi_t(s-1)(2*n);
            b_s := s_t(s-1)(2*n+1); b_lo := lo_t(s-1)(2*n+1); b_hi := hi_t(s-1)(2*n+1);
          end if;
          adj := a_i + 1 = b_i;
          -- 兩種勝負的 c2 先平行算好，再依 c1 比較結果選
          if adj then ca := b_lo; else ca := b_c; end if;
          if a_s < ca then ca := a_s; end if;
          if adj then cb := a_hi; else cb := a_c; end if;
          if b_s < cb then cb := b_s; end if;
          if a_c <= b_c then            -- 同分選左（較小索引）
            c_t(s)(n) <= a_c;  i_t(s)(n) <= a_i;  s_t(s)(n) <= ca;
          else
            c_t(s)(n) <= b_c;  i_t(s)(n) <= b_i;  s_t(s)(n) <= cb;
          end if;
          if a_lo < b_c then lo_t(s)(n) <= a_lo; else lo_t(s)(n) <= b_c; end if;
          if a_c < b_hi then hi_t(s)(n) <= a_c;  else hi_t(s)(n) <= b_hi; end if;
        end loop;
        if s = 1 then
          v_t(s) <= in_valid;
        else
          v_t(s) <= v_t(s-1);
        end if;
      end loop;
    end if;
  end process;

  disp      <= i_t(LOGD)(0);
  min_cost  <= c_t(LOGD)(0);
  min2      <= s_t(LOGD)(0);
  out_valid <= v_t(LOGD);
end architecture;
