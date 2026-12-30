// Fixed-point conversions (16.16): X2Fix rounds and saturates, Fix2X is exact.
typedef int Fixed;
extern Fixed X2Fix(double);
extern double Fix2X(Fixed);

int main(void)
{
	if (X2Fix(1.0) != 0x10000 || X2Fix(-2.5) != -0x28000) return 1;
	if (X2Fix(0.5 / 65536 * 3) != 2) return 2;			// rounds to nearest
	if (X2Fix(40000.0) != 0x7fffffff || X2Fix(-40000.0) != (Fixed)0x80000000) return 3;
	return Fix2X(0x18000) == 1.5 ? 0 : 4;
}
