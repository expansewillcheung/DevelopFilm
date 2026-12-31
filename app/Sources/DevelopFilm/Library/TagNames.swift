import Foundation

/// 主题的中文名。Vision 给的标签是英文标识符, 库里原样存英文; 译名在显示与查询时才换算, 改译名不必动数据库
enum TagNames {
    private struct Entry { let tag: String; let title: String; let words: [String] }
    /// 首次用到时解析一次, 约一千三百行
    private static let entries: [Entry] = table.split(separator: "\n").map { line in
        let p = line.split(separator: " ").map(String.init)
        return Entry(tag: p[0], title: p[1], words: p.dropFirst().map(fold))
    }
    private static let titles = Dictionary(uniqueKeysWithValues: entries.map { ($0.tag, $0.title) })
    private static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil) }

    static func localized(_ tag: String) -> String { titles[tag] ?? tag.replacingOccurrences(of: "_", with: " ") }

    /// 搜索词 → 对应的标识符
    static func matches(in text: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for w in text.split(whereSeparator: \.isWhitespace).map(String.init) where out[w] == nil {
            let tags = find(fold(w))
            if !tags.isEmpty { out[w] = tags }
        }
        return out
    }
    private static func find(_ w: String) -> [String] {
        func hits(_ ok: (String) -> Bool) -> [String] { entries.filter { $0.words.contains(where: ok) }.map(\.tag) }
        if w.count > 1 { return hits { $0.contains(w) } }
        // 单字按包含算, 「花」会带出花生、花椰菜, 「牛」会带出蜗牛: 先只认词表里单列出来的这个字
        let exact = hits { $0 == w }
        if !exact.isEmpty { return exact }
        // 没单列的字看词尾, 中文的类别在最后 (「椅」→ 轮椅、转椅)。「子」「机」这类字命中太多, 等于没有筛选, 不算
        let tail = hits { $0.hasSuffix(w) }
        return tail.count <= 15 ? tail : []
    }

    /// 每行: 标识符 显示名 其他叫法…。显示名不能重复, 否则侧栏里分不清; 单个字只写给真正属于这一类的标签
    private static let table = """
    abacus 算盘
    accordion 手风琴 琴
    acorn 橡果 橡子
    acrobat 杂技演员 杂技
    adult 成人 大人 成年人
    adult_cat 成年猫 猫 猫咪
    agriculture 农业 农田 庄稼
    aircraft 航空器 飞机 飞行器
    airplane 飞机 客机
    airport 机场 航站楼
    airshow 航展 飞行表演
    alley 小巷 巷子 胡同 弄堂
    alligator_crocodile 鳄鱼
    almond 杏仁 扁桃仁
    ambulance 救护车 车
    amusement_park 游乐园 主题乐园 游乐场
    anchovy 鳀鱼 凤尾鱼 鱼
    angelfish 神仙鱼 鱼
    animal 动物
    ant 蚂蚁 虫
    antipasti 意式开胃菜 前菜 冷盘
    anvil 铁砧
    apartment 公寓 居民楼 住宅楼
    apple 苹果
    appliance 家用电器 家电 电器
    apricot 杏子 杏
    apron 围裙
    aquarium 水族馆 海洋馆
    arachnid 蛛形动物 蜘蛛
    arch 拱门 拱形
    archery 射箭 弓箭
    arena 竞技场 体育馆 场馆
    armchair 扶手椅 单人沙发 椅子
    art 艺术 艺术品 美术
    arthropods 节肢动物
    artichoke 洋蓟 朝鲜蓟
    arugula 芝麻菜 火箭菜
    asparagus 芦笋
    athletics 田径 田径运动
    atm 自动取款机 取款机 提款机 ATM
    atv 全地形车 ATV 车
    auditorium 礼堂 观众席 报告厅
    aurora 极光 北极光
    australian_shepherd 澳大利亚牧羊犬 澳牧 狗 犬
    automobile 汽车 小汽车 车
    avocado 牛油果 鳄梨
    axe 斧头 斧子
    baby 婴儿 宝宝 娃娃
    backgammon 双陆棋 棋
    backhoe 挖掘机 反铲挖掘机 挖土机
    backpack 背包 双肩包 书包 包
    bacon 培根 熏肉
    badminton 羽毛球 球
    bag 包袋 袋子 包包 包
    bagel 贝果 百吉饼
    baked_goods 烘焙食品 烘焙 糕点
    baklava 果仁蜜饼 巴克拉瓦
    balcony 阳台
    ball 球 球类
    ballet 芭蕾 芭蕾舞
    ballet_dancer 芭蕾舞演员 舞者
    ballgames 球类运动 球赛 打球 球
    balloon 气球
    balloon_hotair 热气球
    banana 香蕉
    banner 横幅 条幅
    bar 酒吧 吧台
    barbell 杠铃 举重
    barge 驳船 船
    barn 谷仓 粮仓
    barnacle 藤壶
    barracuda 梭鱼 鱼
    barrel 木桶 桶
    baseball 棒球 球
    baseball_bat 棒球棒 球棒 球棍
    baseball_hat 棒球帽 鸭舌帽 帽子
    basenji 巴仙吉犬 狗 犬
    basket_container 篮子 筐
    basketball 篮球 球
    basset 巴吉度犬 狗 犬
    bath 浴缸 洗澡 泡澡
    bathrobe 浴袍 浴衣
    bathroom 卫浴设施 洁具
    bathroom_faucet 浴室水龙头 水龙头
    bathroom_room 浴室 卫生间 洗手间 厕所
    beach 海滩 沙滩 海边
    beagle 比格犬 米格鲁 狗 犬
    bean 豆子 豆类 豆
    beanie 毛线帽 针织帽 帽子
    bear 熊 狗熊 棕熊 黑熊
    bed 床 床铺
    bedding 床上用品 被子 床单 被褥
    bedroom 卧室 睡房
    bee 蜜蜂 虫
    beef 牛肉
    beehive 蜂巢 蜂箱 蜂窝
    beekeeping 养蜂
    beer 啤酒 酒
    beet 甜菜 甜菜根
    begonia 秋海棠 海棠花 花
    bell 铃铛 钟
    bell_pepper 甜椒 彩椒 青椒 灯笼椒
    belltower 钟塔 塔
    bellydance 肚皮舞 舞蹈
    bench 长椅 长凳
    bernese_mountain 伯恩山犬 狗 犬
    berry 浆果 莓果
    bib 围兜 围嘴 口水巾
    bichon 比熊犬 比熊 狗 犬
    bicycle 自行车 单车 脚踏车 车
    billboards 广告牌 看板
    billiards 台球 桌球 撞球 球
    binoculars 双筒望远镜 望远镜
    bird 鸟 鸟类 小鸟
    birdhouse 鸟屋 鸟窝
    birthday_cake 生日蛋糕 蛋糕 生日
    biryani 印度香饭 印度炒饭
    biscotti 意式脆饼 饼干
    biscuit 饼干 司康饼
    bison 野牛 美洲野牛 牛
    blackberry 黑莓
    bleachers 露天看台 看台
    blender 搅拌机 料理机 榨汁机
    blizzard 暴风雪 暴雪 雪
    blocks 积木
    blossom 花朵 开花 花
    blue_sky 蓝天 天 晴天 蓝
    blueberry 蓝莓
    boar 野猪 猪
    board_game 桌游 棋盘游戏 棋
    boat 船 小船 船只
    boathouse 船库 船屋
    bobcat 短尾猫 山猫
    bodyboard 趴板 冲浪板
    bongo_drum 邦戈鼓 鼓
    bonsai 盆景 盆栽
    book 书 书籍 书本 图书
    bookshelf 书架 书柜
    boot 靴子 长靴 鞋
    bottle 瓶子 瓶
    bouquet 花束 捧花 花
    bowl 碗
    bowling 保龄球 球
    bowtie 领结 蝴蝶结
    boxing 拳击
    branch 树枝 枝条
    brass_music 铜管乐器 铜管
    bread 面包
    breakdancing 霹雳舞 街舞 舞蹈
    brick 砖块 砖墙 砖
    brick_oven 砖窑烤炉 窑炉
    bride 新娘
    bridesmaid 伴娘
    bridge 桥 桥梁 大桥
    briefcase 公文包 包
    broccoli 西兰花 青花菜 绿花菜
    broom 扫帚 扫把
    brownie 布朗尼
    bruschetta 意式烤面包片
    bubble_tea 珍珠奶茶 奶茶 茶
    bucket 水桶 桶
    building 建筑 楼房 大楼 建筑物 楼
    bulldog 斗牛犬 狗 犬
    bulldozer 推土机
    bullfighting 斗牛
    bungee 蹦极
    burrito 墨西哥卷饼 卷饼
    bus 公交车 巴士 公共汽车 大巴 车
    butter 黄油 牛油
    butterfly 蝴蝶
    cabinet 柜子 橱柜 柜
    cableway 索道 缆车
    cactus 仙人掌 仙人球
    cage 笼子
    cake 蛋糕
    cake_regular 普通蛋糕 蛋糕
    cakestand 蛋糕架 点心架
    calculator 计算器
    calendar 日历 月历
    caliper 卡尺 卡钳
    camel 骆驼
    camera 相机 照相机 摄影机
    camping 露营 野营
    candle 蜡烛
    candlestick 烛台
    candy 糖果 糖
    candy_cane 拐杖糖 糖
    candy_other 其他糖果 糖
    canine 犬科动物 犬 狗
    canoe 独木舟 划艇 船
    cantaloupe 哈密瓜 网纹瓜 瓜
    canyon 峡谷 山谷
    caprese 番茄奶酪沙拉 卡普里沙拉
    car 轿车 小汽车 汽车 车
    car_seat 汽车座椅 安全座椅
    caramel 焦糖 糖
    cardboard_box 纸箱 纸板箱 箱子
    carnation 康乃馨 花
    carnival 狂欢节 嘉年华
    carousel 旋转木马
    carrot 胡萝卜 红萝卜
    cart 手推车 推车
    carton 纸盒 盒子
    cashew 腰果
    casino 赌场
    casserole 砂锅菜 焗菜
    cassette 磁带 卡带
    castle 城堡
    cat 猫 猫咪
    caterpillar 毛毛虫 虫
    cauliflower 花椰菜 菜花 白花菜
    cave 洞穴 山洞 溶洞
    cd 光盘 光碟 CD
    celebration 庆祝 庆典 派对 聚会
    celery 芹菜
    celestial_body 天体 星球 星
    celestial_body_other 其他天体 星球 星
    cellar 地窖 酒窖
    cello 大提琴 琴
    centipede 蜈蚣 虫
    cephalopod 头足类 章鱼 乌贼 鱿鱼
    cereal 谷物麦片 麦片
    ceremony 典礼 仪式
    cetacean 鲸豚类 鲸鱼
    chainsaw 链锯 油锯 电锯
    chair 椅子 座椅
    chair_other 其他椅子 椅子
    chairlift 登山吊椅 吊椅缆车 缆车
    chaise 贵妃榻 躺椅
    chalkboard 黑板
    chameleon 变色龙
    chandelier 吊灯 水晶灯 灯
    chart 图表
    checkbook 支票簿 支票
    cheerleading 啦啦队 啦啦操
    cheese 奶酪 芝士 乳酪
    cheesecake 芝士蛋糕 奶酪蛋糕 蛋糕
    cheetah 猎豹 豹子 豹
    cherry 樱桃 车厘子
    chess 国际象棋 棋
    chestnut 栗子 板栗
    chewing_gum 口香糖
    chihuahua 吉娃娃 狗 犬
    child 儿童 孩子 小孩 小朋友
    chimney 烟囱
    chinchilla 龙猫 毛丝鼠
    chives 细香葱 葱
    chocolate 巧克力
    chocolate_chip 巧克力豆
    chopsticks 筷子
    christmas_decoration 圣诞装饰 圣诞节
    christmas_tree 圣诞树 圣诞节 树
    chrysanthemum 菊花 花
    cigar 雪茄
    cigarette 香烟 烟
    cilantro 香菜 芫荽
    circuit_board 电路板 主板
    circus 马戏团 马戏
    citrus_fruit 柑橘类水果 柑橘
    cityscape 城市 城市风光 都市 城景 城
    clam 蛤蜊 蛤蚌
    clarinet 单簧管 黑管
    classroom 教室 课堂
    cliff 悬崖 峭壁
    cloak 斗篷 披风
    clock 时钟 钟 钟表
    clock_tower 钟楼 塔
    closet 衣柜 衣橱 柜
    clothesline 晾衣绳 晾衣服
    clothespin 晾衣夹 衣夹
    clothing 服饰 衣服 服装
    cloudy 多云 阴天 云 云彩 白云 乌云
    clover 三叶草 四叶草 草
    clown 小丑
    clownfish 小丑鱼 鱼
    cockatoo 凤头鹦鹉 鹦鹉 鸟
    cocktail 鸡尾酒 酒
    coconut 椰子
    coffee 咖啡
    coffee_bean 咖啡豆
    coin 硬币 钱币
    coleslaw 凉拌卷心菜 卷心菜沙拉
    collie 柯利犬 边境牧羊犬 边牧 狗 犬
    compass 指南针 罗盘
    computer 电脑 计算机
    computer_keyboard 电脑键盘 键盘
    computer_monitor 电脑显示器 显示器 屏幕
    computer_mouse 鼠标
    computer_tower 电脑主机 机箱
    concert 演唱会 音乐会 演出
    conch 海螺
    condiment 调味品 酱料 蘸酱
    conference 会议 大会
    consumer_electronics 电子产品 数码产品
    container 容器
    convertible 敞篷车 车
    conveyance 运载工具
    cookie 曲奇 饼干
    cookware 炊具 锅具
    coral_reef 珊瑚礁 珊瑚
    cord 线绳 电线 绳子
    corgi 柯基犬 柯基 狗 犬
    corkscrew 开瓶器
    corn 玉米
    cornflower 矢车菊 花
    cosmetic_tool 化妆工具 化妆刷 化妆品
    costume 戏服 装扮
    cougar 美洲狮
    coupon 优惠券
    cow 牛 奶牛 母牛 黄牛
    cowboy_hat 牛仔帽 帽子
    coyote_wolf 狼 郊狼 野狼
    crab 螃蟹 蟹
    cranberry 蔓越莓
    crane_construction 起重机 塔吊 吊车
    crate 板条箱 箱子
    credit_card 信用卡 银行卡
    creek 小溪 溪流 溪
    crepe 可丽饼 薄饼
    crib 婴儿床
    cricket_sport 板球 球
    croissant 牛角面包 可颂 羊角面包
    crosswalk 斑马线 人行横道
    crowd 人群 人山人海
    cruise_ship 游轮 邮轮 船
    crutch 拐杖
    cubicle 办公隔间 工位
    cucumber 黄瓜 青瓜
    cup 杯子 杯
    cupcake 纸杯蛋糕 蛋糕
    currency 货币 纸币 钞票 钱
    curry 咖喱
    curtain 窗帘 帘子
    cutting_board 砧板 菜板 案板
    cycling 骑行 骑车 自行车运动
    dachshund 腊肠犬 腊肠狗 狗 犬
    daffodil 水仙花 水仙 花
    dahlia 大丽花 花
    daikon 白萝卜 萝卜
    daisy 雏菊 花
    dalmatian 斑点狗 大麦町犬 狗 犬
    dam 水坝 大坝 堤坝
    dancing 舞蹈 跳舞
    dandelion 蒲公英 花
    dartboard 飞镖盘 飞镖
    dashboard 仪表盘 中控台
    daytime 白天
    decanter 醒酒器
    deck 木平台 露台 甲板
    decoration 装饰 装饰品 摆件
    decorative_plant 观赏植物 盆栽 绿植
    deejay 打碟师 DJ
    deer 鹿 小鹿 梅花鹿
    desert 沙漠 荒漠 戈壁
    desk 书桌 办公桌 桌子
    dessert 甜点 甜品
    diagram 示意图 图解
    dial 刻度盘 表盘
    diaper 尿布 纸尿裤 尿不湿
    dice 骰子 色子
    dill 莳萝
    dining_room 餐厅房间 饭厅 餐厅
    dinosaur 恐龙
    diorama 微缩场景 沙盘 模型
    dirt_road 土路 泥路 路
    disco_ball 迪斯科球 镜面球
    dishwasher 洗碗机
    diskette 软盘
    diving 潜水 跳水
    doberman 杜宾犬 狗 犬
    dock 船坞 码头
    document 文档 文件
    dog 狗 小狗 狗狗 犬
    doll 玩偶 洋娃娃 娃娃
    dolphin 海豚
    dome 穹顶 圆顶
    domicile 住宅 住所 民居
    domino 多米诺骨牌 骨牌
    donkey 驴 驴子 毛驴
    donut 甜甜圈
    door 门 房门
    dove 白鸽 鸽子 鸟
    dragon_parade 舞龙 舞狮
    dragonfly 蜻蜓 虫
    dressage 盛装舞步 马术
    drink 饮品 饮料
    drinking_glass 玻璃杯 杯子 杯
    driveway 私家车道 车道
    drone_machine 无人机
    drum 鼓 架子鼓
    dumbbell 哑铃
    dumpling 饺子 水饺 蒸饺
    durian 榴莲
    eagle 鹰 老鹰 雕 鸟
    earmuffs 耳罩 耳套
    easel 画架
    easter_egg 复活节彩蛋 彩蛋
    edamame 毛豆 豆
    egg 鸡蛋 蛋
    eggplant 茄子
    electric_fan 电风扇 风扇
    elephant 大象 象
    elevator 电梯 升降机
    elk 马鹿 麋鹿 鹿
    embers 余烬 炭火
    engine_vehicle 发动机 引擎
    entertainer 表演者 艺人
    envelope 信封
    equestrian 马术 骑马
    escalator 自动扶梯 扶梯
    eucalyptus_tree 桉树 树
    evergreen 常青树 松树 树
    extinguisher 灭火器
    eyeglasses 眼镜
    fairground 露天游乐场 游乐场
    falafel 炸鹰嘴豆丸子
    farm 农场 牧场
    fedora 软呢帽 礼帽 帽子
    feline 猫科动物 猫
    fence 围栏 栅栏 篱笆
    fencing_sport 击剑
    ferns 蕨类 蕨
    ferret 雪貂 貂
    ferris_wheel 摩天轮
    fig 无花果
    figurine 小雕像 手办 人偶
    fire 火 着火
    firecracker 鞭炮 爆竹
    fireplace 壁炉
    firetruck 消防车 车
    fireworks 烟花 烟火 焰火
    fish 鱼 鱼类
    fishbowl 圆鱼缸 鱼缸
    fishing 钓鱼 垂钓 捕鱼
    fishtank 鱼缸 水族箱
    flag 旗帜 旗子 国旗 旗
    flagpole 旗杆
    flame 火焰 火苗 火
    flamingo 火烈鸟 鸟
    flan 焦糖布丁 布丁
    flashlight 手电筒
    flipchart 活动挂图 翻页板
    flipper 脚蹼 蛙鞋
    flower 花 花卉 鲜花 花朵
    flower_arrangement 插花 花艺 花
    flute 长笛
    folding_chair 折叠椅 椅子
    foliage 枝叶 树叶 叶子
    fondue 奶酪火锅 巧克力火锅
    food 美食 食物 食品
    foosball 桌上足球
    football 美式橄榄球 美式足球 橄榄球 球
    footwear 鞋类 鞋子 鞋
    forest 森林 树林 林
    fork 叉子
    forklift 叉车
    formula_one_car 方程式赛车 F1 赛车 车
    fountain 喷泉
    fox 狐狸
    frame 相框 画框 框
    fried_chicken 炸鸡 鸡
    fried_egg 煎蛋 荷包蛋 蛋
    fries 薯条 炸薯条
    frisbee 飞盘
    frog 青蛙 蛙
    frozen 冰冻 冻结 结冰
    frozen_dessert 冷冻甜点 冷饮 冰品
    fruit 水果 果实 果
    fruitcake 水果蛋糕 蛋糕
    furniture 家具
    gamepad 游戏手柄 手柄
    games 游戏
    garage 车库
    garden 花园 庭院 园林
    gargoyle 滴水兽 石像鬼
    garlic 大蒜 蒜
    gas_mask 防毒面具
    gastropod 腹足类 蜗牛 螺
    gazebo 凉亭 亭子
    gears 齿轮
    gecko 壁虎 守宫
    gerbil 沙鼠 鼠
    german_shepherd 德国牧羊犬 德牧 狼狗 狗 犬
    geyser 间歇泉
    gift 礼物 礼品 礼盒
    gift_card 礼品卡
    gingerbread 姜饼 姜饼屋
    giraffe 长颈鹿
    glacier 冰川 冰河
    glove 手套
    glove_other 其他手套 手套
    go_kart 卡丁车 车
    goat 山羊 羊
    goggles 护目镜 泳镜 雪镜
    goldfish 金鱼 鱼
    golf 高尔夫 高尔夫运动 球
    golf_ball 高尔夫球 球
    golf_club 高尔夫球杆 球杆
    golf_course 高尔夫球场
    gown 礼服 晚礼服 长裙
    graduation 毕业 毕业典礼
    graffiti 涂鸦
    grain 谷物 粮食
    grand_prix 赛车大奖赛 赛车
    grape 葡萄 提子
    grapefruit 西柚 葡萄柚
    grass 草地 草坪 草 草原
    grater 刨丝器 擦丝器
    grave 坟墓 墓地 墓碑 墓
    green_beans 四季豆 豆角 豆
    greenhouse 温室 大棚
    greyhound 灵缇犬 灰狗 狗 犬
    grill 烤架 烧烤 烤炉
    grilled_chicken 烤鸡 鸡
    groom 新郎
    guacamole 牛油果酱
    guava 番石榴 芭乐
    guitar 吉他 琴
    gull 海鸥 鸟
    guppy 孔雀鱼 鱼
    gymnastics 体操
    gyoza 日式煎饺 煎饺 锅贴
    habanero 哈瓦那辣椒 辣椒
    ham 火腿
    hamburger 汉堡 汉堡包
    hammer 锤子 榔头
    hammock 吊床
    hamster 仓鼠 鼠
    handwriting 手写 手写字 字迹
    hangar 机库
    hangglider 滑翔翼 滑翔伞
    harbour 港口 港湾 海港
    hardhat 安全帽
    harp 竖琴 琴
    hat 帽子
    haze 雾霾 雾 薄雾 雾气
    headgear 头饰 头部装备
    headphones 耳机
    health_club 健身房 健身
    hedgehog 刺猬
    helicopter 直升机
    helmet 头盔
    henna 海娜手绘 汉娜手绘
    herb 香草 药草 草药
    heron 苍鹭 白鹭 鹭 鸟
    high_chair 儿童高脚椅 餐椅
    high_heel 高跟鞋 鞋
    hiking 徒步 远足 登山 爬山
    hill 丘陵 小山 山坡 山
    hippopotamus 河马
    hockey 冰球 曲棍球 球
    holly 冬青
    honey 蜂蜜
    honeydew 白兰瓜 蜜瓜 瓜
    hoodie 连帽衫 卫衣
    hookah 水烟
    horse 马 马匹 骏马
    horseshoe 马蹄铁
    hospital 医院 病房
    hotdog 热狗
    hound 猎犬 狗 犬
    hourglass 沙漏
    house_single 独栋房屋 房屋 房子 别墅 房 屋
    houseboat 居住船 船屋 船
    housewares 家居用品 日用品
    hula 草裙舞 呼啦舞 舞蹈
    hummingbird 蜂鸟 鸟
    hummus 鹰嘴豆泥
    hunting 狩猎 打猎
    hurdle 跨栏
    husky 哈士奇 二哈 狗 犬
    hydrant 消防栓 消火栓
    hyena 鬣狗
    ice 冰 冰块
    ice_cream 冰淇淋 冰激凌 雪糕
    ice_skates 冰鞋 溜冰鞋
    ice_skating 滑冰 溜冰 花样滑冰
    iceberg 冰山
    igloo 冰屋 雪屋
    iguana 鬣蜥
    illustrations 插画 插图 漫画
    insect 昆虫 虫子 虫
    interior_room 室内空间 房间
    interior_shop 商店内部 商店 店铺
    irish_wolfhound 爱尔兰猎狼犬 狗 犬
    iron_clothing 熨斗 熨衣服
    island 岛屿 小岛 海岛 岛
    ivy 常春藤 爬山虎
    jack_o_lantern 南瓜灯 万圣节
    jack_russell_terrier 杰克罗素梗 狗 犬
    jacket 夹克 外套
    jacuzzi 按摩浴缸
    jalapeno 墨西哥辣椒 辣椒
    jar 罐子 广口瓶 罐
    jeans 牛仔裤 裤子
    jeep 吉普车 越野车 车
    jello 果冻
    jelly 果酱 果子冻
    jellyfish 水母 海蜇
    jetski 水上摩托 摩托艇
    jewelry 首饰 珠宝 饰品
    jigsaw 拼图
    jockey_horse 赛马骑师 骑师 赛马
    joystick 摇杆 操纵杆
    jug 水壶 壶
    juggling 抛接杂耍 杂耍
    juice 果汁
    juicer 榨汁机
    jungle 丛林 雨林
    kangaroo 袋鼠
    karaoke 卡拉OK KTV 唱歌
    kayak 皮划艇 船
    kebab 烤肉串 烤串 肉串
    keg 酒桶 啤酒桶 桶
    kettle 烧水壶 水壶 壶
    keypad 数字键盘 按键
    kickboxing 踢拳 自由搏击
    kilt 苏格兰裙 裙子
    kimono 和服
    kitchen 厨房设施 厨具
    kitchen_countertop 厨房台面 灶台
    kitchen_faucet 厨房水龙头 水龙头
    kitchen_oven 厨房烤箱 烤箱
    kitchen_room 厨房
    kitchen_sink 厨房水槽 水槽 洗碗池
    kite 风筝
    kiteboarding 风筝冲浪 冲浪
    kitten 小猫 奶猫 猫咪 猫
    kiwi 猕猴桃 奇异果
    knife 刀 刀具 小刀
    koala 考拉 树袋熊
    kohlrabi 苤蓝 大头菜
    koi 锦鲤 鲤鱼 鱼
    lab_coat 实验服 白大褂
    ladle 汤勺 长柄勺
    ladybug 瓢虫 虫
    lake 湖 湖泊 湖水
    lamp 灯具 台灯 灯
    lamppost 路灯 灯柱 灯
    land 陆地 大地
    lantern 灯笼 提灯 灯
    laptop 笔记本电脑 电脑
    laundry_machine 洗衣机
    lava 熔岩 岩浆
    leash 牵引绳 狗绳
    leek 韭葱 大葱 葱
    lemon 柠檬
    lemongrass 香茅
    lemur 狐猴
    leopard 豹子 花豹 豹
    leotard 紧身舞衣 体操服
    lettuce 生菜
    library 图书馆 书房
    license_plate 车牌
    lifejacket 救生衣
    lifesaver 救生圈
    light 灯光 光线 灯 光
    light_bulb 灯泡 灯
    lighter 打火机
    lighthouse 灯塔 塔
    lightning 闪电 打雷
    lily 百合 百合花 花
    lime 青柠
    limousine 加长轿车 礼车 车
    lion 狮子 狮
    lionfish 狮子鱼 蓑鲉 鱼
    liquid 液体
    liquor 烈酒 白酒 洋酒 酒
    living_room 客厅 起居室
    lizard 蜥蜴
    llama 羊驼 大羊驼
    loafer 乐福鞋 鞋
    lobster 龙虾 虾
    lollipop 棒棒糖 糖
    luggage 行李
    lychee 荔枝
    lynx 猞猁
    macadamia 夏威夷果 澳洲坚果
    machine 机械 机器
    mackerel 鲭鱼 青花鱼 鱼
    magazine 杂志
    mailbox 邮箱 信箱 邮筒
    malamute 阿拉斯加犬 阿拉斯加雪橇犬 狗 犬
    malinois 马里努阿犬 马犬 狗 犬
    mallet 木槌 槌子
    mammal 哺乳动物
    mandarine 橘子 桔子 蜜橘
    mango 芒果
    mangosteen 山竹
    mangrove 红树林
    manhole 井盖 下水道
    map 地图
    maple_tree 枫树 枫叶 红叶 树
    margarita 玛格丽特酒 鸡尾酒 酒
    marigold 万寿菊 金盏花 花
    marshmallow 棉花糖 糖
    marsupial 有袋动物
    martial_arts 武术 功夫 格斗
    martini 马提尼 鸡尾酒 酒
    mask 面具 口罩
    mast 桅杆
    mastiff 獒犬 藏獒 狗 犬
    matches 火柴
    material 材质 材料
    matzo 逾越节薄饼 无酵饼
    measuring_tape 卷尺 软尺
    meat 肉类 肉
    meatball 肉丸 丸子
    medal 奖牌 勋章
    media 媒体载体
    medicine 药品 药 药片
    megalith 巨石遗迹 巨石阵
    megaphone 扩音器 喇叭
    melon 甜瓜 瓜
    microphone 麦克风 话筒
    microscope 显微镜
    microwave 微波炉
    military_uniform 军装 军服 迷彩服
    milkshake 奶昔
    millipede 马陆 千足虫 虫
    mistletoe 槲寄生
    mitten 连指手套 手套
    moccasin 莫卡辛鞋 软皮鞋 鞋
    mojito 莫吉托 鸡尾酒 酒
    mollusk 软体动物
    money 钱 现金
    monitor_lizard 巨蜥 蜥蜴
    monorail 单轨列车 轻轨
    monument 纪念碑 名胜古迹
    moon 月亮 月球 满月 月
    moose 驼鹿 鹿
    mop 拖把
    moss 苔藓 青苔
    moth 飞蛾 蛾子 虫
    motocross 摩托车越野赛 越野摩托
    motorcycle 摩托车 机车 摩托 车
    motorhome 房车 旅居车 车
    motorsport 赛车运动 赛车
    mountain 山 高山 山脉 山峰 大山
    mousetrap 捕鼠器 老鼠夹
    mower 割草机 除草机
    muffin 玛芬 松饼
    mug 马克杯 杯子 杯
    museum 博物馆 美术馆 展览
    mushroom 蘑菇 菌菇
    music 音乐
    musical_instrument 乐器
    mussel 贻贝 青口 淡菜
    mustard 芥末酱 黄芥末
    naan 印度烤饼 馕
    nachos 墨西哥玉米片 玉米片
    nascar 纳斯卡赛车 赛车
    necktie 领带
    nectarine 油桃
    nest 鸟巢 巢穴 鸟窝
    newfoundland 纽芬兰犬 狗 犬
    newspaper 报纸
    night_sky 夜空 星空 星星 夜 星
    nightclub 夜店 夜总会 迪厅
    nut 坚果 干果
    oak_tree 橡树 树
    oar 船桨 桨
    oatmeal 燕麦粥 燕麦片
    obelisk 方尖碑
    ocean 海 大海 海洋 海边 海水
    office_supplies 办公用品 文具
    omelet 煎蛋卷 欧姆蛋 蛋
    onion 洋葱
    optical_equipment 光学设备 光学仪器
    oranges 橙子 橙
    orchard 果园
    orchestra 管弦乐团 交响乐团 乐队
    orchid 兰花 蝴蝶兰 花
    organ_instrument 管风琴 风琴 琴
    origami 折纸
    ostrich 鸵鸟 鸟
    otter 水獭 海獭
    outdoor 户外 室外
    oven 烤箱 烤炉
    owl 猫头鹰 鸟
    oyster 生蚝 牡蛎
    pacifier 安抚奶嘴 奶嘴
    paella 西班牙海鲜饭 海鲜饭
    paintball 彩弹射击 彩弹
    paintbrush 画笔 油漆刷 笔刷
    painting 绘画 油画 画作 画
    palm_tree 棕榈树 椰子树 椰树 树
    pan 平底锅 煎锅 锅
    pancake 薄煎饼 松饼 煎饼
    panda 大熊猫 熊猫
    papaya 木瓜
    paper_bag 纸袋
    parachute 降落伞
    parade 游行 巡游
    parakeet 长尾鹦鹉 虎皮鹦鹉 鹦鹉 鸟
    parasailing 拖曳伞 水上滑翔伞
    park 公园
    parking_lot 停车场
    parrot 鹦鹉 鸟
    passionfruit 百香果
    passport 护照
    pasta 意大利面 意面 面食 面
    pastry 酥皮点心 糕点 点心
    path 小径 小路 路
    patio 露台庭院 露台 院子
    payphone 公用电话 电话亭
    pea 豌豆 豆
    peach 桃子 桃
    peacock 孔雀 鸟
    peanut 花生
    pear 梨 梨子
    pecan 碧根果 山核桃
    pelican 鹈鹕 鸟
    pen 笔 钢笔 圆珠笔
    penguin 企鹅
    people 人物 人像 人 人们
    pepper_veggie 辣椒
    pepperoni 意大利辣香肠 香肠
    peregrine 游隼 隼 鸟
    performance 表演 演出
    pergola 藤架 廊架
    persimmon 柿子 柿
    petunia 矮牵牛 花
    phone 手机 电话
    piano 钢琴 琴
    pickle 腌黄瓜 酸黄瓜 泡菜
    pie 馅饼 派
    pier 栈桥 码头
    pierogi 波兰饺子
    pig 猪 小猪
    pigeon 鸽子 鸟
    piggybank 存钱罐 储蓄罐
    pillow 枕头 抱枕
    pineapple 菠萝 凤梨
    ping_pong 乒乓球 球
    pipe 管子 管道 烟斗
    pistachio 开心果
    pita 皮塔饼 口袋饼
    pitbull 比特犬 狗 犬
    pizza 披萨 比萨
    plant 植物
    plate 盘子 碟子 盘
    play_card 扑克牌 纸牌
    playground 儿童乐园 游乐场 操场
    pliers 钳子
    plum 李子 梅子
    podium 讲台 领奖台
    poinsettia 一品红 圣诞红 花
    poker 扑克 德州扑克
    pole 杆子 柱子 杆
    police_car 警车 车
    polka_dots 波点 圆点图案
    polo 马球 球
    pomegranate 石榴
    pomeranian 博美犬 博美 狗 犬
    poncho 套头斗篷 披风
    poodle 贵宾犬 泰迪 狗 犬
    pool 泳池 游泳池
    popcorn 爆米花
    popsicle 冰棍 冰棒 雪糕
    porch 门廊
    porcupine 豪猪
    portal 门洞 入口
    porthole 舷窗
    pot_cooking 汤锅 锅
    potato 土豆 马铃薯
    poultry 禽肉 家禽
    power_saw 电动锯 电锯
    prairie_dog 土拨鼠 草原犬鼠
    pretzel 椒盐卷饼 蝴蝶脆饼
    printed_page 印刷品 书页
    printer 打印机
    propeller 螺旋桨
    puck 冰球饼
    pudding 布丁
    puffer_fish 河豚 鱼
    puffin 海鹦 鸟
    pug 巴哥犬 八哥犬 狗 犬
    pulley 滑轮
    pumpkin 南瓜 瓜
    puppet 木偶 布偶 提线木偶
    purse 女式手袋 手提包 手袋 包
    putt 高尔夫推杆 推杆
    puzzles 益智玩具 拼图
    pylon 高压电塔 电塔 电线塔 塔
    pyramid 金字塔
    pyrotechnics 焰火表演 焰火 烟火
    python 蟒蛇 蛇
    quesadilla 墨西哥奶酪饼
    quinoa 藜麦
    rabbit 兔子 兔
    raccoon 浣熊
    racquet 球拍 网球拍
    radish 萝卜 樱桃萝卜
    rafting 漂流
    railroad 铁路
    rainbow 彩虹
    rake 耙子
    rambutan 红毛丹
    ramen 拉面 日式拉面 面条 面
    rangoli 印度彩绘 蓝果丽
    raptor 猛禽 老鹰
    raspberry 树莓 覆盆子
    rat 老鼠 鼠
    ratchet 棘轮扳手
    rattlesnake 响尾蛇 蛇
    raven 乌鸦 渡鸦 鸟
    raw_glass 玻璃
    receipt 收据 小票 发票
    record 唱片 黑胶唱片
    recreation 休闲娱乐 娱乐
    red_envelope 红包 利是
    red_wine 红葡萄酒 红酒 酒
    refrigerator 冰箱
    reptile 爬行动物
    restaurant 餐厅 饭店 餐馆
    retriever 寻回犬 金毛 拉布拉多 狗 犬
    rhinoceros 犀牛
    rhubarb 大黄
    rice 米饭 大米 饭 米
    rice_field 稻田 水稻田 梯田
    rickshaw 人力车 黄包车 三轮车
    ridgeback 脊背犬 罗得西亚脊背犬 狗 犬
    rim 轮毂 轮圈
    rink 溜冰场 滑冰场
    risotto 意大利烩饭 烩饭
    river 河流 河 江 江河
    road 道路 公路 马路 路
    road_other 其他道路 路
    road_safety_equipment 道路安全设施 路障 交通锥
    rock_climbing 攀岩
    rocket 火箭
    rocks 岩石 石头 礁石
    rodent 啮齿动物 鼠
    rodeo 牛仔竞技
    roe 鱼子 鱼籽酱
    rollercoaster 过山车 云霄飞车
    rollerskates 轮滑鞋 旱冰鞋
    rollerskating 轮滑 溜旱冰
    rolling_pin 擀面杖
    roof 屋顶 房顶
    rope 绳子 绳索
    rose 玫瑰 玫瑰花 月季 蔷薇 花
    rosemary 迷迭香
    rotisserie 旋转烤肉 烤肉
    rottweiler 罗威纳犬 狗 犬
    roulette 轮盘赌
    rowboat 划艇 小船 船
    rugby 英式橄榄球 橄榄球 球
    ruins 遗迹 废墟 古迹 遗址
    sack 麻袋 布袋
    saddle 马鞍
    safety_vest 反光背心 安全背心
    sailboat 帆船 船
    saint_bernard 圣伯纳犬 狗 犬
    salad 沙拉
    salami 萨拉米香肠 香肠
    salmon 三文鱼 鲑鱼 鱼
    samba 桑巴 桑巴舞 舞蹈
    samosa 咖喱角
    sand 沙 沙子
    sand_dune 沙丘 沙漠
    sandal 凉鞋 拖鞋 鞋
    sandcastle 沙堡 沙滩城堡
    sandpiper 矶鹬 鹬 鸟
    sandwich 三明治
    sangria 桑格利亚酒 酒
    santa_claus 圣诞老人 圣诞节
    sardine 沙丁鱼 鱼
    sari 纱丽
    satay 沙爹 沙爹肉串
    sauerkraut 德国酸菜 酸菜
    sausage 香肠 腊肠
    saxophone 萨克斯 萨克斯管
    scallop 扇贝 带子
    scarab 圣甲虫 甲虫 虫
    scarecrow 稻草人
    scarf 围巾 丝巾
    schnauzer 雪纳瑞 狗 犬
    scissors 剪刀
    scone 司康
    scooter 踏板车 滑板车 电动车 车
    scoreboard 记分牌 计分板
    scorpion 蝎子
    scrambled_eggs 炒蛋 炒鸡蛋 蛋
    screenshot 截图 屏幕截图 截屏
    screwdriver 螺丝刀 改锥
    scuba 水肺潜水 潜水
    seabass 海鲈鱼 鲈鱼 鱼
    seafood 海鲜
    seahorse 海马
    seal 海豹
    sealion 海狮
    seashell 贝壳
    seasonings 调料 佐料
    seat 座位 坐椅
    seaweed 海藻 海草 海带
    seed 种子
    seesaw 跷跷板
    semi_truck 半挂卡车 货车 卡车 车
    sequoia 红杉 巨杉 树
    sesame 芝麻
    setter 雪达犬 塞特犬 狗 犬
    sewing 缝纫 缝纫机 针线
    shark 鲨鱼 鱼
    shawarma 沙威玛 土耳其烤肉
    shed 棚屋 工具房
    sheep 绵羊 羊 羊群
    sheepdog 牧羊犬 狗 犬
    shellfish 贝类 甲壳类
    shellfish_prepared 熟制贝类 海鲜菜
    shipyard 造船厂 船厂
    shoes 鞋子 鞋
    shopping_cart 购物车
    shore 岸边 海岸 海边 湖边
    shower 淋浴 花洒
    shrub 灌木 灌木丛
    sidewalk 人行道
    sign 标牌 标志 招牌 牌子
    silo 筒仓 粮仓
    singer 歌手 唱歌
    skateboard 滑板
    skateboarding 滑板运动
    skatepark 滑板公园
    skating 滑冰轮滑 溜冰
    skeleton 骨架 骷髅 骨骼
    ski_boot 滑雪靴 雪靴
    ski_equipment 滑雪装备 滑雪用具
    skiing 滑雪
    skull 头骨 骷髅头
    skunk 臭鼬
    sky 天空 天
    skydiving 跳伞 高空跳伞
    skyscraper 高楼 摩天大楼 摩天楼 楼
    sled 雪橇
    sledding 滑雪橇 玩雪橇
    slide_toy 滑梯
    smokestack 工业烟囱 烟囱
    smoking_item 烟具 吸烟
    smoothie 冰沙 思慕雪
    snail 蜗牛
    snake 蛇
    snake_other 其他蛇类 蛇
    snapdragon 金鱼草 花
    snapper 鲷鱼 鱼
    sneaker 运动鞋 球鞋 鞋
    snorkeling 浮潜 潜水
    snow 雪 雪景 下雪 积雪
    snowball 雪球 打雪仗
    snowboard 单板滑雪板 滑雪板
    snowboarding 单板滑雪 滑雪
    snowman 雪人
    snowmobile 雪地摩托
    snowshoe 雪鞋
    soccer 足球 踢球 球
    sock 袜子
    soda 汽水 可乐 苏打水
    sofa 沙发
    softball 垒球 球
    solar_panel 太阳能板 光伏板
    sombrero 墨西哥宽边帽 帽子
    souffle 舒芙蕾
    soup 汤 羹汤
    souvlaki 希腊烤肉串 烤肉串
    spaghetti 意大利细面 意面 面条 面
    spaniel 西班牙猎犬 可卡犬 狗 犬
    spareribs 排骨 肋排
    sparkler 仙女棒 手持烟花
    sparkling_wine 起泡酒 香槟 酒
    sparrow 麻雀 鸟
    spatula 锅铲 刮刀
    speakers_music 音箱 音响 喇叭
    speedboat 快艇 摩托艇 船
    spice 香料
    spider 蜘蛛
    spiderweb 蜘蛛网 蛛网
    spinach 菠菜
    spoon 勺子 汤匙 调羹
    sport 运动 体育
    sports_equipment 体育器材 运动器材
    sportscar 跑车 车
    spotlight 聚光灯 射灯 灯
    springroll 春卷
    sprinkler 洒水器 喷头
    squash_sport 壁球 球
    squirrel 松鼠
    stadium 体育场 球场
    stained_glass 彩绘玻璃 花窗玻璃 彩色玻璃
    stairs 楼梯 台阶 阶梯
    starfish 海星
    starfruit 杨桃
    statue 雕像 雕塑 塑像
    steak 牛排
    steamer_cookware 蒸锅 蒸笼
    stereo 立体声音响 音响
    stethoscope 听诊器
    sticky_note 便利贴 便签
    stingray 黄貂鱼 魔鬼鱼 鳐鱼 鱼
    stir_fry 炒菜 小炒
    stool 凳子 板凳
    stopwatch 秒表
    storefront 店面 门面 商店 橱窗
    stork 鹳 白鹳 鸟
    storm 风暴 暴风雨
    stove 炉灶 灶台 炉子
    straw_drinking 吸管
    straw_hay 干草 稻草 草垛
    strawberry 草莓
    street 街道 街景 街头 街
    street_sign 路牌 路标
    streetcar 有轨电车 电车
    stretcher 担架
    string_instrument 弦乐器
    stroller 婴儿车 婴儿推车
    structure 建筑结构 构筑物
    strudel 果馅卷 苹果卷
    stuffed_animals 毛绒玩具 公仔 毛绒玩偶
    submarine_water 潜水艇 潜艇
    sugar_cube 方糖 糖
    suit 西装 西服
    suitcase 行李箱 旅行箱 箱子
    sumo 相扑
    sun 太阳 阳光
    sunbathing 日光浴 晒太阳
    sundial 日晷
    sunfish 太阳鱼 翻车鱼 鱼
    sunflower 向日葵 葵花 花
    sunflower_seeds 葵花籽 瓜子
    sunglasses 太阳镜 墨镜
    sunhat 遮阳帽 太阳帽 帽子
    sunset_sunrise 日出日落 日出 日落 夕阳 朝霞 晚霞
    surfboard 冲浪板
    surfing 冲浪
    sushi 寿司
    suv 越野车 SUV 车
    swan 天鹅 鸟 鹅
    swimming 游泳
    swimsuit 泳装 泳衣 比基尼
    swing_playground 秋千
    swivel_chair 转椅 办公椅 椅子
    sword 剑 刀剑 宝剑
    swordfish 剑鱼 旗鱼 鱼
    syringe 注射器 针筒
    tabbouleh 塔布勒沙拉
    table 桌子 餐桌
    tableware 餐具
    tachometer 转速表
    taco 塔可 墨西哥夹饼
    taffy 太妃糖 糖
    tambourine 铃鼓 手鼓
    tapas 西班牙小吃
    tapioca_pearls 珍珠粉圆 粉圆
    taro 芋头
    tattoo 纹身 刺青
    tea_drink 茶 茶水 茶饮
    teapot 茶壶 壶
    teen 青少年 少年
    telescope 天文望远镜 望远镜
    television 电视 电视机
    tempura 天妇罗
    tennis 网球 球
    tent 帐篷
    tequila 龙舌兰酒 酒
    teriyaki 照烧 照烧鸡
    terrarium 生态瓶 微景观
    terrier 梗犬 狗 犬
    textile 织物 布料 纺织品
    theater 剧院 剧场 电影院
    thermometer 温度计 体温计
    thermos 保温杯 保温瓶
    thermostat 温控器
    thunderstorm 雷暴 雷雨
    tiara 冠冕 皇冠 王冠
    ticket 票 门票 车票
    tiger 老虎 虎
    timepiece 钟表 计时器
    tiramisu 提拉米苏
    tire 轮胎 车胎
    toad 蟾蜍 癞蛤蟆
    toaster 烤面包机 吐司机
    toaster_oven 台式烤箱 小烤箱 烤箱
    toilet_seat 马桶 马桶座圈 坐便器
    tomato 番茄 西红柿
    tool 工具
    toolbox 工具箱
    tornado 龙卷风
    tortilla 墨西哥薄饼 玉米饼
    tortoise 陆龟 乌龟 龟
    toucan 巨嘴鸟 鸟
    tower 塔 高塔 塔楼
    toy 玩具
    track_rail 铁轨 轨道
    tractor 拖拉机
    traffic_light 红绿灯 交通灯 信号灯
    trail 步道 山路 路
    train 火车 列车 高铁
    train_real 真实列车 火车
    train_station 火车站 车站 站台 地铁站
    train_toy 玩具火车
    trampoline 蹦床
    tramway 电车轨道 电车
    trash_can 垃圾桶 垃圾箱 桶
    treadmill 跑步机
    tree 树木 树 大树
    tricycle 三轮车 儿童三轮车 车
    tripod 三脚架
    trombone 长号
    trophy 奖杯
    trout 鳟鱼 鱼
    truck 卡车 货车 车
    trumpet 小号
    tuba 大号
    tulip 郁金香 花
    tuna 金枪鱼 吞拿鱼 鱼
    tunnel 隧道
    turmeric 姜黄
    turntable 唱片机 黑胶唱机
    turtle 海龟 乌龟 龟
    tuxedo 燕尾服 西装
    typewriter 打字机
    ukulele 尤克里里 琴
    umbrella 雨伞 伞 遮阳伞
    underwater 水下 海底
    ungulates 有蹄动物
    urchin 海胆
    utensil 器具 用具
    vacuum 吸尘器
    van 厢式车 商务车 车
    vase 花瓶
    vegetable 蔬菜 青菜 菜
    vegetation 植被
    vehicle 交通工具 车辆 车
    vehicle_toy 玩具车
    videogame 电子游戏 电玩 游戏
    vineyard 葡萄园
    violin 小提琴 琴
    vizsla 维兹拉犬 狗 犬
    volcano 火山 山
    volleyball 排球 球
    vulture 秃鹫 鸟
    waffle 华夫饼 格子松饼
    wagon 四轮拖车 马车
    wakeboarding 尾波滑水 滑水
    wallet 钱包 皮夹
    walrus 海象
    warship 军舰 战舰 船
    wasabi 山葵 芥末
    washbasin 洗手池 洗脸盆 洗手台
    watch 手表 腕表
    water 水 水面
    water_body 水域 水体
    watercraft 船只 船 船舶
    waterfall 瀑布
    watering_can 洒水壶 浇水壶 壶
    watermelon 西瓜 瓜
    watermill 水车 水磨坊
    waterpolo 水球 球
    watersport 水上运动
    waterways 水道 运河 河道
    wedding 婚礼 结婚
    wedding_cake 婚礼蛋糕 蛋糕
    wedding_dress 婚纱
    weight_scale 体重秤 秤
    weimaraner 威玛犬 魏玛犬 狗 犬
    wetland 湿地 沼泽
    wetsuit 潜水服 湿衣
    whale 鲸鱼 鲸
    wheat 小麦 麦田 麦子
    wheel 车轮 轮子
    wheelbarrow 独轮车 手推车
    wheelchair 轮椅
    whisk 打蛋器
    white_bread 白面包 吐司 面包
    white_wine 白葡萄酒 酒
    whiteboard 白板
    willow 柳树 杨柳 树
    winch 绞盘 绞车
    wind_turbine 风力发电机 风电 风车
    windmill 风车
    window 窗 窗户 窗口
    windsurfing 帆板 风帆冲浪
    wine 葡萄酒 酒 红酒
    wine_bottle 葡萄酒瓶 酒瓶
    winter_sport 冬季运动 冰雪运动
    wonton 馄饨 云吞
    wood_natural 原木 木头
    wood_processed 木制品 木材 木板
    woodpecker 啄木鸟 鸟
    woodwind 木管乐器
    workout 健身 锻炼
    worm 蠕虫 蚯蚓 虫
    wreath 花环 花圈
    wrench 扳手
    wrestling 摔跤
    xylophone 木琴 琴
    yacht 游艇 船
    yarn 毛线 纱线
    yoga 瑜伽
    yogurt 酸奶
    yolk 蛋黄 蛋
    zebra 斑马
    zoo 动物园
    zucchini 西葫芦
    """
}
