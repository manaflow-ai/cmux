// Test fixture: a Mac daemon's replies, captured read-only on 2026-12-02 with ids renamed (MacSidebarOrderTests).

extension MacSidebarCapture {
    /// A Nightly Mac in daily use (2026-12-02): 15 listed workspaces, two groups (one collapsed), a pin; its sidebar document and personal order agree.
    static let liveNightly = MacSidebarCapture(
        registryID: "s0",
        /// `list-workspaces`, daemon order: key, resource id, legacy pinned flag (1).
        workspaces: """
k0 ws_r0 0
k1 ws_r1 0
k2 ws_r2 0
k3 ws_r3 0
k4 ws_r4 0
k5 ws_r5 0
k6 ws_r6 1
k7 ws_r7 0
k8 ws_r8 0
k9 ws_r9 0
k10 ws_r10 0
k11 ws_r11 0
k12 ws_r12 0
k13 ws_r13 0
k14 ws_r14 0
""",
        /// `list-personal` rows: session, key, index, group (`-` none).
        personalRows: """
s0 k9 0 -
s0 k10 1 -
s0 k12 2 g0
s0 k4 3 g0
s0 k11 4 g0
s0 k13 5 g0
s0 k15 6 -
s0 k16 7 -
s0 k17 8 -
s0 k18 9 -
s0 k19 10 -
s0 k20 11 -
s0 k21 12 -
s0 k22 13 -
s0 k23 14 -
s0 k24 15 -
s0 k25 16 g1
s0 k26 17 -
s0 k27 18 g1
s0 k28 19 g1
s0 k29 20 g1
s0 k30 21 g1
s0 k31 22 g1
s0 k32 23 g1
s0 k33 24 g1
s0 k34 25 g1
s0 k35 26 g0
s0 k3 27 g0
s0 k36 28 g0
s0 k37 29 g0
s0 k38 30 g0
s0 k39 31 g0
s0 k40 32 g0
s0 k41 33 -
s0 k42 34 -
s0 k43 35 -
s0 k44 36 -
s0 k45 37 -
s0 k46 38 -
s0 k47 39 -
s0 k48 40 -
s0 k49 41 -
s0 k50 42 -
s0 k51 43 -
s0 k52 44 -
s0 k53 45 -
s0 k54 46 -
s0 k55 47 -
s0 k56 48 -
s0 k57 49 -
s0 k58 50 -
s0 k59 51 -
s0 k60 52 -
s0 k61 53 -
s0 k62 54 -
s0 k63 55 -
s0 k64 56 -
s0 k65 57 -
s0 k66 58 -
s0 k67 59 -
s0 k68 60 -
s0 k69 61 -
s0 k70 62 -
s0 k71 63 -
s0 k72 64 -
s0 k73 65 -
s0 k74 66 -
s0 k75 67 -
s0 k76 68 -
s0 k77 69 -
s0 k78 70 -
s0 k79 71 -
s0 k80 72 -
s0 k81 73 -
s0 k82 74 -
s0 k6 75 -
s0 k83 76 g0
s0 k84 77 -
s0 k85 78 g0
s0 k86 79 g0
s0 k87 80 g0
s0 k88 81 -
s0 k89 82 -
s0 k90 83 -
s0 k91 84 -
s0 k92 85 -
s0 k93 86 -
s0 k94 87 -
s0 k95 88 -
s0 k96 89 g1
s0 k97 90 g1
s0 k98 91 -
s0 k99 92 g1
s0 k100 93 g1
s0 k101 94 g1
s0 k102 95 g1
s0 k103 96 -
s0 k104 97 g1
s0 k105 98 g1
s0 k106 99 g1
s0 k107 100 -
s0 k108 101 -
s0 k109 102 -
s0 k110 103 -
s0 k111 104 -
s0 k112 105 -
s0 k113 106 -
s0 k114 107 -
s0 k115 108 -
s0 k116 109 -
s0 k117 110 -
s0 k118 111 -
s0 k0 112 -
s0 k14 113 g1
s0 k119 114 -
s0 k5 115 g1
s0 k120 116 -
s0 k121 117 -
s0 k122 118 -
s0 k123 119 -
s0 k124 120 -
s0 k125 121 -
s0 k126 122 -
s0 k127 123 -
s0 k128 124 -
s0 k129 125 -
s0 k130 126 -
s0 k131 127 -
s0 k132 128 -
s0 k133 129 -
s0 k134 130 -
s0 k135 131 -
s0 k136 132 -
s0 k137 133 -
s0 k138 134 -
s0 k139 135 -
s0 k140 136 g1
s0 k141 137 g1
s0 k142 138 g1
s0 k143 139 -
s0 k144 140 -
s0 k145 141 -
s0 k146 142 -
s0 k147 143 -
s0 k148 144 -
s0 k149 145 -
s0 k150 146 -
s0 k151 147 -
s0 k152 148 -
s0 k153 149 -
s0 k154 150 -
s0 k155 151 -
s0 k156 152 -
s0 k157 153 -
s0 k158 154 -
s0 k159 155 -
s0 k160 156 -
s0 k161 157 -
s0 k162 158 -
s0 k163 159 -
s0 k164 160 -
s0 k165 161 -
s0 k166 162 -
s0 k167 163 -
s0 k168 164 -
s0 k169 165 -
s0 k170 166 -
s0 k171 167 -
s0 k172 168 -
s0 k173 169 -
s0 k174 170 -
s0 k175 171 -
s0 k176 172 -
s0 k177 173 -
s0 k178 174 -
s0 k179 175 -
s0 k180 176 -
s0 k181 177 -
s0 k182 178 -
s0 k183 179 -
s0 k184 180 -
s0 k185 181 g1
s0 k186 182 g1
s0 k187 183 g1
s0 k188 184 g1
s0 k189 185 g1
s0 k190 186 g1
s0 k7 187 g1
s0 k191 188 g1
s0 k8 189 g1
s0 k2 190 g1
s0 k192 191 g1
s0 k193 192 g1
s0 k194 193 g1
s0 k195 194 g1
s0 k196 195 g1
s0 k197 196 g1
s0 k198 197 g1
s0 k199 198 -
s0 k200 199 -
s0 k201 200 -
s0 k202 201 -
s0 k203 202 -
s0 k204 203 -
s0 k205 204 g1
s0 k206 205 g1
s0 k207 206 g1
s0 k208 207 g1
s0 k209 208 g1
s0 k210 209 -
s0 k211 210 -
s0 k212 211 -
s0 k213 212 -
s0 k214 213 g1
s0 k215 214 g1
s0 k216 215 g1
s0 k217 216 g1
s0 k218 217 g1
s0 k219 218 -
s0 k220 219 -
s0 k221 220 -
s0 k222 221 g1
s0 k223 222 g1
s0 k224 223 g1
s0 k225 224 g1
s0 k226 225 g1
s0 k227 226 g1
s0 k228 227 g1
s0 k229 228 -
s0 k230 229 g1
s0 k231 230 g1
s0 k232 231 g1
s0 k233 232 g1
s0 k234 233 g1
s0 k235 234 g1
s0 k236 235 g1
s0 k237 236 g1
s0 k238 237 g1
s0 k239 238 g1
s0 k240 239 g1
s0 k241 240 g1
s0 k242 241 g1
s0 k243 242 g1
s0 k244 243 g1
s0 k245 244 g1
s0 k246 245 -
s0 k247 246 g1
s0 k248 247 -
s0 k249 248 -
s0 k250 249 -
s0 k251 250 -
s0 k252 251 -
s0 k253 252 g1
s0 k254 253 -
s0 k255 254 g1
s0 k256 255 -
s0 k257 256 -
s0 k258 257 -
s0 k259 258 g1
s0 k260 259 g1
s0 k261 260 g1
s0 k262 261 g1
s0 k263 262 g1
s0 k264 263 -
s0 k265 264 -
s0 k266 265 g1
s0 k267 266 g1
s0 k268 267 g1
s0 k269 268 -
s0 k270 269 -
s0 k271 270 -
s0 k272 271 g1
s0 k273 272 -
s0 k274 273 -
s0 k275 274 g1
s0 k276 275 g1
s0 k277 276 g1
s0 k278 277 g1
s0 k279 278 g1
s0 k280 279 g1
s0 k281 280 -
s0 k282 281 -
s0 k283 282 -
s0 k284 283 -
s0 k285 284 -
s0 k286 285 -
s0 k287 286 -
s0 k288 287 -
s0 k289 288 g1
s0 k290 289 g1
s0 k291 290 g1
s0 k292 291 g1
s0 k293 292 g1
s0 k294 293 g1
s0 k295 294 g1
s0 k296 295 g1
s0 k297 296 g1
s0 k298 297 g1
s0 k299 298 g1
s0 k300 299 -
s0 k301 300 g1
s0 k302 301 -
s0 k303 302 g1
s0 k304 303 g1
s0 k305 304 g1
s0 k306 305 g1
s0 k307 306 g1
s0 k308 307 g1
s0 k309 308 g1
s0 k310 309 g1
s0 k311 310 g1
s0 k312 311 g1
s0 k313 312 g1
s0 k314 313 -
s0 k315 314 -
s0 k316 315 g1
s0 k317 316 g1
s0 k318 317 g1
s0 k319 318 -
s0 k320 319 -
s0 k321 320 -
s0 k1 321 -
s0 k322 322 g1
s0 k323 323 -
s0 k324 324 g1
s0 k325 325 g1
s0 k326 326 g1
s0 k327 327 -
s0 k328 328 -
s0 k329 329 g1
s0 k330 330 g1
s0 k331 331 g1
s0 k332 332 g1
s0 k333 333 g1
s0 k334 334 g1
s0 k335 335 g1
s0 k336 336 g1
s0 k337 337 g1
s0 k338 338 g1
s0 k339 339 g1
s0 k340 340 g1
s0 k341 341 g1
s0 k342 342 g1
s0 k343 343 g1
s0 k344 344 g1
s0 k345 345 g1
s0 k346 346 g1
s0 k347 347 g1
s0 k348 348 g1
s0 k349 349 g1
s0 k350 350 g1
s0 k351 351 g1
s0 k352 352 g1
s0 k353 353 g1
s0 k354 354 g1
s0 k355 355 g1
s0 k356 356 g1
s0 k357 357 g1
s0 k358 358 g1
s0 k359 359 g1
s0 k360 360 g1
s0 k361 361 g1
s0 k362 362 g1
s0 k363 363 g1
s0 k364 364 -
s0 k365 365 g1
s0 k366 366 -
s0 k367 367 g1
s0 k368 368 g1
s0 k369 369 -
s0 k370 370 -
s0 k371 371 -
s0 k372 372 -
s0 k373 373 -
s0 k374 374 -
s0 k375 375 -
s0 k376 376 -
s0 k377 377 -
s0 k378 378 -
s0 k379 379 -
s0 k380 380 -
s0 k381 381 -
s0 k382 382 -
s0 k383 383 -
s0 k384 384 g1
s0 k385 385 g1
s0 k386 386 g1
s0 k387 387 g1
s0 k388 388 g1
s0 k389 389 g1
s0 k390 390 g1
s0 k391 391 g1
s0 k392 392 g1
s0 k393 393 g1
s0 k394 394 g1
s0 k395 395 g1
s0 k396 396 g1
s0 k397 397 g1
s0 k398 398 g1
s0 k399 399 g1
s0 k400 400 g1
s0 k401 401 g1
s0 k402 402 -
s0 k403 403 g1
s0 k404 404 g1
s0 k405 405 -
s0 k406 406 -
s0 k407 407 -
s0 k408 408 -
s0 k409 409 -
s0 k410 410 -
s0 k411 411 -
s0 k412 412 -
s0 k413 413 -
s0 k414 414 -
s0 k415 415 -
s0 k416 416 -
s0 k417 417 -
s0 k418 418 -
s0 k419 419 -
s0 k420 420 -
s0 k421 421 -
s0 k422 422 g1
s0 k423 423 g1
s0 k424 424 g1
s0 k425 425 -
s0 k426 426 -
s0 k427 427 -
s0 k428 428 -
s0 k429 429 -
s0 k430 430 g1
s0 k431 431 g1
s0 k432 432 g1
s0 k433 433 g1
s0 k434 434 g1
s0 k435 435 g1
s0 k436 436 -
s0 k437 437 -
s0 k438 438 -
s0 k439 439 -
s0 k440 440 -
s0 k441 441 -
s0 k442 442 -
s0 k443 443 -
s0 k444 444 -
s0 k445 445 -
s0 k446 446 -
s1 k447 447 -
""",
        /// `list-personal` groups: id, index, top_index, collapsed, color.
        personalGroups: """
g1 0 321 1 blue
g0 1 112 0 none
""",
        /// `sidebar.get` workspace (w) and group (g) items: id, section, order, parent (`-`), then the ref (session, resource id) or collapsed and color.
        documentItems: """
w itm_w_s0_ws_r15 sec_pinned W - s0 ws_r15
w itm_w_s0_ws_r6 sec_pinned X - s0 ws_r6
w itm_w_s0_ws_r9 sec_m_s0 0r - s0 ws_r9
w itm_w_s0_ws_r10 sec_m_s0 0s - s0 ws_r10
g g0 sec_m_s0 T - 0 none
w itm_w_s0_ws_r12 sec_m_s0 0000000000000000W g0 s0 ws_r12
w itm_w_s0_ws_r4 sec_m_s0 0000000000000000X g0 s0 ws_r4
w itm_w_s0_ws_r11 sec_m_s0 0000000000000000Z g0 s0 ws_r11
w itm_w_s0_ws_r13 sec_m_s0 0000000000000000b g0 s0 ws_r13
w itm_w_s0_ws_r3 sec_m_s0 00000000000000W g0 s0 ws_r3
w itm_w_s0_ws_r0 sec_m_s0 V - s0 ws_r0
g itm_g_g1 sec_m_s0 kG - 1 blue
w itm_w_s0_ws_r14 sec_m_s0 0000000000000000000m itm_g_g1 s0 ws_r14
w itm_w_s0_ws_r5 sec_m_s0 0000000000000000000n itm_g_g1 s0 ws_r5
w itm_w_s0_ws_r7 sec_m_s0 000000000000000000W itm_g_g1 s0 ws_r7
w itm_w_s0_ws_r8 sec_m_s0 000000000000000000g itm_g_g1 s0 ws_r8
w itm_w_s0_ws_r2 sec_m_s0 3 itm_g_g1 s0 ws_r2
w itm_w_s0_ws_r1 sec_m_s0 l - s0 ws_r1
w itm_w_s2_ws_r16 sec_m_s2 V - s2 ws_r16
w itm_w_s1_ws_r17 sec_m_s1 W - s1 ws_r17
w itm_w_s1_ws_r18 sec_m_s1 X - s1 ws_r18
w itm_w_s3_ws_r19 sec_m_s3 V - s3 ws_r19
w itm_w_s4_ws_r20 sec_m_s4 V - s4 ws_r20
""",
        /// `sidebar_layout.get` Pinned tiles: item id, ref value.
        layoutPins: """
itm_w_s0_ws_r15 s0:ws_r15
itm_w_s0_ws_r6 s0:ws_r6
"""
    )
}
