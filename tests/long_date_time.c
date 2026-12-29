// UC date conversions (local time): CFAbsoluteTime to LongDateTime (64-bit
// seconds since 1904) and back, by value; 32-bit seconds to CFAbsoluteTime.
extern int UCConvertCFAbsoluteTimeToLongDateTime(double, long long *);
extern int UCConvertLongDateTimeToCFAbsoluteTime(long long, double *);
extern int UCConvertSecondsToCFAbsoluteTime(unsigned seconds, double *);

int main(void)
{
	long long a = 7, b = 7;
	if (UCConvertCFAbsoluteTimeToLongDateTime(400000000.5, &a)) return 1;
	if (UCConvertCFAbsoluteTimeToLongDateTime(400000100.0, &b) || b - a != 100) return 2;
	if (a < 3000000000ll || a > 3500000000ll) return 3;		// 2013, give or take a time zone
	double back = 0;
	if (UCConvertLongDateTimeToCFAbsoluteTime(a, &back) || back != 400000000.0) return 4;
	if (UCConvertLongDateTimeToCFAbsoluteTime(a + (1ll << 32), &back) || back != 400000000.0 + 4294967296.0) return 5;
	double t = 0;
	if (UCConvertSecondsToCFAbsoluteTime((unsigned)a, &t) || t != 400000000.0) return 6;
	return 0;
}
