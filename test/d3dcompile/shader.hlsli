static const float pi = 3.14159265358979;

float gaussian(float x) {
    return exp(-0.5 * x * x) / sqrt(2.0 * pi);
}
